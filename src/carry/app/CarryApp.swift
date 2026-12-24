import SwiftUI
import AppKit
import AVFoundation
import AudioToolbox
import CoreAudio
import Speech
import UserNotifications

// The bridge owns one child. Private pipes have no address to expose and close
// on app exit. Failed writes are never replayed automatically.
final class Worker {
    private let queue = DispatchQueue(label: "carry.core")
    private var process: Process?
    private var input: FileHandle?
    private var output: FileHandle?
    private var pending = Data()   // bytes read past the last reply's newline
    func stop() { process?.terminate() }
    func call(_ request: [String: Any], completion: @escaping (Result<[String: Any], Error>) -> Void) {
        queue.async {
            do {
                if self.process?.isRunning != true {
                    let p = Process(), stdin = Pipe(), stdout = Pipe()
                    // A packaged app carries its own Python; one built by `carry app install`
                    // points at the installed Carry's interpreter instead.
                    let resources = Bundle.main.resourceURL!
                    var python = resources.appendingPathComponent("python/bin/python3")
                    if !FileManager.default.fileExists(atPath: python.path),
                       let text = try? String(contentsOf: resources.appendingPathComponent("python-path.txt"), encoding: .utf8) {
                        let path = text.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !path.isEmpty { python = URL(fileURLWithPath: path) }
                    }
                    p.executableURL = python
                    p.arguments = ["-I", "-B", "-u", "-m", "carry.desktop"]
                    p.standardInput = stdin; p.standardOutput = stdout
                    p.standardError = FileHandle.nullDevice
                    p.currentDirectoryURL = Bundle.main.resourceURL
                    try p.run()
                    self.process = p; self.input = stdin.fileHandleForWriting; self.output = stdout.fileHandleForReading
                    self.pending = Data()
                }
                let current = self.process!
                let timer = DispatchSource.makeTimerSource(queue: .global())
                timer.schedule(deadline: .now() + 120)
                timer.setEventHandler { if current.isRunning { current.terminate() } }
                timer.resume()
                defer { timer.cancel() }
                var data = try JSONSerialization.data(withJSONObject: request)
                data.append(10)
                try self.input!.write(contentsOf: data)
                // Whatever the pipe holds, 64 KB at a time: a byte per read took a system call per
                // byte, which made a large reply (the notes list) arrive noticeably late.
                let fd = self.output!.fileDescriptor
                var chunk = [UInt8](repeating: 0, count: 65_536)
                var response = Data()
                while true {
                    if let newline = self.pending.firstIndex(of: 10) {
                        response = self.pending.subdata(in: self.pending.startIndex..<newline)
                        self.pending = self.pending.subdata(in: (newline + 1)..<self.pending.endIndex)
                        break
                    }
                    if self.pending.count > 16_000_000 { throw UIError(L("Core response exceeded the app limit.")) }
                    let count = chunk.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
                    if count < 0 && errno == EINTR { continue }
                    guard count > 0 else { throw UIError(L("Core stopped. Refresh to reconnect; check the result before repeating a write.")) }
                    self.pending.append(contentsOf: chunk[0..<count])
                }
                guard let object = try JSONSerialization.jsonObject(with: response) as? [String: Any] else { throw UIError(L("Invalid core response.")) }
                if object["ok"] as? Bool != true { throw UIError(object["error"] as? String ?? "Core request failed.") }
                completion(.success(object["result"] as? [String: Any] ?? [:]))
            } catch {
                self.process?.terminate(); self.process = nil; self.pending = Data()
                completion(.failure(error))
            }
        }
    }
}

struct UIError: LocalizedError {
    var message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? {
        switch message {
        case "github_cli_missing": return L("This build is missing GitHub support. Use the complete Carry pilot package.")
        case "github_access_failed": return L("GitHub could not read this repository. Sign in and check that your account has access.")
        case "github_unreachable", "github_download_failed": return L("GitHub could not be reached. Check your connection and retry.")
        case "invalid_github_repository": return L("Enter a GitHub repository URL or owner/repository.")
        case "github_no_markdown_in_folder": return L("No Markdown files were found in that folder. Check the repository, branch and folder.")
        case "model_download_failed", "model_download_incomplete": return L("The model download did not finish. Check your connection and try again.")
        case "no_connected_assistant": return T("No assistant is connected to summarise it: connect Claude Code or Codex under Settings › Assistants, then retry.",
                                                "Özetleyecek bağlı bir asistan yok: Ayarlar › Asistanlar bölümünden Claude Code ya da Codex'i bağlayın, sonra yeniden deneyin.")
        case "meeting_summary_running": return T("This meeting is already being transcribed or summarised.", "Bu toplantı zaten yazıya dökülüyor ya da özetleniyor.")
        case "whisper_runtime_missing": return T("This Mac cannot run Whisper (it needs Apple Silicon); the live transcript stays.", "Bu Mac Whisper'ı çalıştıramıyor (Apple Silicon gerekir); canlı transkript kalır.")
        case "reranker_install_failed": return L("The relevance model could not be installed. Try again; the embedding model may already be ready.")
        case "ollama_runtime_missing": return L("This build is missing its model runtime. Use the complete Carry pilot package or install Ollama.")
        case "ollama_start_failed": return L("The local model service could not start. Open Ollama and retry.")
        case "workspace_not_initialized": return L("This folder has no Carry workspace. Create one or open an existing workspace folder.")
        case "workspace_already_initialized": return L("This folder already has a workspace. Use Open workspace.")
        case "duplicate_source_id": return L("That source ID is already in use. Choose a different ID.")
        case "invalid_source_id": return L("Use lowercase letters, numbers, hyphens or underscores for the source ID.")
        case "nested_source_roots": return L("This folder overlaps an existing source. Choose a separate folder.")
        case "state_dir_inside_source_root": return L("Keep Carry’s workspace folder at <notes folder>/.carry/state or outside your Markdown source folders.")
        case "settings_changed_since_preview", "settings_changed_during_apply": return L("Settings changed after the preview. Refresh and review a new preview. If setup was interrupted, use its rollback entry.")
        case "settings_changed_since_install", "settings_changed_during_rollback": return L("Settings changed after setup. Rollback stopped to preserve those edits. Review the changed files before disconnecting.")
        case "existing_carry_connection_conflict", "existing_carry_hook_conflict": return L("This project already has a different Carry connection. Review or roll back that setup before replacing it.")
        case "preview_again_required": return L("The preview expired when the core restarted or the workspace changed. Preview the connection again.")
        case "proposal_changed_since_review", "target_content_changed", "target_revision_changed", "record_changed_during_review_commit": return L("The draft or its source changed. Select the decision again and review the new diff before accepting.")
        case "client_unavailable": return L("The client CLI was not found. Install it or select its executable path.")
        case "unsupported_version": return L("Update the client: Claude Code 2.1.196 or newer, or Codex CLI 0.153.4 or newer, is required.")
        case "hooks_disabled": return L("Codex hooks are disabled. Enable hooks in Codex before opting in to capture.")
        case "vault_target_not_empty": return L("That folder already has notes. Choose an empty folder for a new vault, or add your existing notes folder as a source below.")
        case "vault_target_not_directory": return L("Choose a folder, not a file, for the new vault.")
        case "vault_changed_since_preview": return L("The vault folder changed after the preview. Preview again before creating the vault.")
        case "workspace_vault_source_read_only": return L("This vault is connected read-only. Prompt capture needs a writable vault source.")
        case "invalid_vault_request": return L("Choose a language and whether to record prompts, then preview again.")
        case "source_read_only": return L("This is a read-only copy of a GitHub knowledge base. Change it on GitHub; Carry picks up the change at the next sync.")
        case "team_source_read_only": return L("This is your team's knowledge base; Carry only reads it. Change it in its folder with your assistant, by the team's rules, then commit and push.")
        case "harvest_needs_own_notes": return L("Session recaps go to your own notes folder, and only the team's knowledge base is connected. Add your own notes in Settings › Note folders.")
        case "source_root_missing": return L("This source folder is not available. Reconnect the drive or check the folder in Settings › Sources.")
        case "source_file_missing", "note_not_found": return L("That note no longer exists at this path. Refresh the vault list.")
        case "note_too_large": return L("This file is too large to preview here. Open it in your editor.")
        case "setting_out_of_range", "invalid_setting": return L("One of the values is outside its allowed range. Check the numbers and save again.")
        case "invalid_schedule_time": return L("Choose a valid time for the nightly harvest.")
        case "no_sources": return L("Add a Markdown folder or vault in Settings › Sources first.")
        case "index_failed": return T("The search index could not be updated this time, usually because a note changed while it was being prepared. Carry tries again by itself within a minute; your notes are fine.",
                                      "Arama indeksi bu sefer güncellenemedi; çoğu zaman tam o sırada bir not değiştiği için olur. Carry bir dakika içinde kendisi yeniden dener; notlarınıza bir şey olmadı.")
        case "profile_invalid_email": return T("Enter your company mail, like name@company.com.", "Şirket mailinizi girin, örneğin ad@sirket.com.")
        case "profile_name_required": return T("Choose your name, or write it if it is not in the list.", "Adınızı seçin; listede yoksa yazın.")
        case "profile_email_domain": return T("Use your company mail; this one is not on your team's domain.", "Şirket mailinizi kullanın; bu mail ekibinizin alan adında değil.")
        case "trello_connect_failed": return T("Carry could not keep the Trello connection. Try again.", "Carry Trello bağlantısını kaydedemedi. Tekrar deneyin.")
        case "trello_unauthorized": return T("Trello no longer accepts Carry's permission. Connect again.", "Trello, Carry'ye verilen izni artık kabul etmiyor. Yeniden bağlanın.")
        case "trello_keychain_failed", "trello_needs_keychain": return T("Trello's permission could not be saved in the Keychain. Try again.", "Trello izni Anahtar Zinciri'ne kaydedilemedi. Tekrar deneyin.")
        case "trello_team_key_missing": return T("Your team's Trello connection is not set up yet: its key is not in the team notes. Once it is, you connect in one click.", "Ekibin Trello bağlantısı henüz kurulmamış: anahtarı ekip notlarında yok. Eklenince tek tıkla bağlanırsınız.")
        case "trello_port_busy": return T("Another app on this Mac holds the address Trello sends you back to (localhost:47821). Quit it and try again.", "Bu Mac'te başka bir uygulama, Trello'nun sizi geri gönderdiği adresi (localhost:47821) tutuyor. O uygulamayı kapatıp tekrar deneyin.")
        case "trello_denied": return T("Carry was not allowed in Trello. Try again if you want.", "Trello'da Carry'ye izin verilmedi. İsterseniz yeniden deneyin.")
        case "trello_timeout": return T("Trello did not answer within ten minutes. Try again.", "Trello'dan on dakika içinde yanıt gelmedi. Yeniden deneyin.")
        case "trello_token_invalid": return T("Trello's answer could not be read. Try again.", "Trello'nun yanıtı okunamadı. Yeniden deneyin.")
        case "item_already_decided", "item_not_found": return T("This item was already decided; the list is refreshed.", "Bu madde zaten karara bağlanmış; liste yenilendi.")
        case "item_not_unsure": return T("This item is no longer marked unsure; the list is refreshed.", "Bu madde artık şüpheli değil; liste yenilendi.")
        case "undo_not_available": return T("Only the latest decision of a recap can be taken back, for two days.", "Bir özetin yalnızca en son kararı, iki gün içinde geri alınabilir.")
        case "undo_changed_since": return T("The recap or its daily note changed after this decision, so it cannot be taken back. Change the daily note by hand if needed.", "Bu karardan sonra özet ya da günlük not değişti; o yüzden geri alınamıyor. Gerekirse günlük notu elle düzeltin.")
        default:
            if message.hasPrefix("trello_unreachable") || message.hasPrefix("trello_http") {
                return T("Trello could not be reached. Check your connection; Carry tries again by itself.", "Trello'ya ulaşılamadı. Bağlantınızı kontrol edin; Carry kendisi yeniden dener.")
            }
            // A code nobody has worded yet: say so in a sentence, the code kept for whoever helps.
            if message.range(of: #"^[a-z0-9_.:-]+$"#, options: .regularExpression) != nil {
                return T("Something did not work (\(message)). Try again; if it keeps happening, tell your team.", "Bir şey yolunda gitmedi (\(message)). Tekrar deneyin; sürerse ekibinize söyleyin.")
            }
            return message
        }
    }
}

// MARK: - Localization
// English strings are the keys; Turkish lives in `TR` below. Switching language only
// re-renders views, so every visible string goes through L().

enum Lang {
    static var code: String = UserDefaults.standard.string(forKey: "language") ?? (Locale.preferredLanguages.first?.hasPrefix("tr") == true ? "tr" : "en")
    static var locale: Locale { Locale(identifier: code == "tr" ? "tr_TR" : "en_US") }
}
func L(_ s: String) -> String { Lang.code == "tr" ? (TR[s] ?? s) : (EN[s] ?? s) }
func L(_ s: String, _ args: CVarArg...) -> String { String(format: L(s), locale: Lang.locale, arguments: args) }
/// Display name for common frontmatter values (type, status, sensitivity); the raw value stays in Properties.
func metaValue(_ value: String) -> String { Lang.code == "tr" ? (TR["meta." + value] ?? value) : value }
func languageName(_ vaultLanguage: String) -> String { vaultLanguage == "Turkish" ? "Türkçe" : vaultLanguage == "English" ? "English" : vaultLanguage }
func modeTitle(_ tag: String) -> String? {
    switch tag {
    case "semantic_assistant": return T("By meaning, my own assistant checks the results", "Anlamına göre, sonuçları kendi asistanım kontrol eder")
    case "keyword_assistant": return T("By words, my own assistant checks the results", "Kelimelerine göre, sonuçları kendi asistanım kontrol eder")
    case "accurate_multilingual": return T("By meaning, a large model on this Mac checks the results", "Anlamına göre, sonuçları bu Mac'teki büyük model kontrol eder")
    default: return nil
    }
}

func presetLabel(_ preset: String) -> String {
    if let title = modeTitle(preset) { return title }
    switch preset {
    case "semantic_assistant": return T("Search by meaning", "Anlama göre arama")
    case "keyword_assistant": return T("Word matching", "Kelime eşleştirme")
    case "accurate_multilingual": return L("Accurate multilingual search")
    case "custom": return L("Custom configuration")
    default: return preset.isEmpty ? "—" : preset
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    static let worker = Worker()
    /// With Carry Meet in the menu bar, closing the window leaves Carry running there.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        MainActor.assumeIsolated { !meetingMenuBar && !MeetingRecorder.shared.recording }
    }
    /// Set the icon ourselves: Dock and Stage Manager can keep a stale cached icon for an
    /// app rebuilt in place.
    func applicationDidFinishLaunching(_ notification: Notification) {
        if let icon = Bundle.main.image(forResource: "Carry") { NSApp.applicationIconImage = icon }
        MeetingNotice.setUp(self)
        MainActor.assumeIsolated { MeetingWatcher.shared.start(); MeetingRecorder.shared.recover() }
    }
    /// A meeting being recorded or saved is saved before Carry quits. A save that fails or takes
    /// over 30 s leaves its journal, and the next launch offers it again.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        MainActor.assumeIsolated {
            let recorder = MeetingRecorder.shared
            guard recorder.recording || recorder.saving else { return .terminateNow }
            var replied = false
            let reply = { if !replied { replied = true; NSApp.reply(toApplicationShouldTerminate: true) } }
            DispatchQueue.main.asyncAfter(deadline: .now() + 30) { reply() }
            if recorder.recording { recorder.stop { reply() } } else { recorder.whenSaved { reply() } }
            return .terminateLater
        }
    }
    func applicationWillTerminate(_ notification: Notification) { Self.worker.stop() }
    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .sound])
    }
    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        let action = response.actionIdentifier
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                let recorder = MeetingRecorder.shared
                switch action {
                case "start": recorder.start(title: MeetingWatcher.shared.pendingTitle)
                case "stop": recorder.stop()
                default: MainWindow.show(); recorder.openMeetings += 1
                }
            }
            completionHandler()
        }
    }
}

@MainActor final class Model: ObservableObject {
    @Published var workspace = ProcessInfo.processInfo.environment["CARRY_DESKTOP_WORKSPACE"] ?? UserDefaults.standard.string(forKey: "workspace") ?? ""
    @Published var snapshot: [String: Any] = [:]
    @Published var review: [String: Any] = [:]
    @Published var preview: [String: Any] = [:]
    @Published var busy = false
    @Published var error = ""
    @Published var notice = ""
    /// The Review decision the notice reports and may take back: path, source_id, undo id, and the notice it belongs to.
    @Published var undoable: [String: Any] = [:]
    /// Bumped when a recap's files go back after an undo, so its questions are read again.
    @Published var digestEpoch = 0
    /// Bumped after any Review decision, so the list of unsure items is read again.
    @Published var reviewChanged = 0
    @Published var localTest = "Not tested"
    @Published var githubLogin: [String: Any] = [:]
    @Published var repositories: [[String: Any]] = []
    @Published var nextRepositoryPage: Int? = nil
    @Published var githubAccount = ""
    @Published var job: [String: Any] = [:]
    // Navigation, settings and the vault browser.
    @Published var page = ProcessInfo.processInfo.environment["CARRY_START_PAGE"] ?? "Tasks"
    @Published var language = Lang.code {
        didSet { Lang.code = language; UserDefaults.standard.set(language, forKey: "language"); parseFiles() }
    }
    @Published var settingsTab = "General"
    @Published var connectionFormOpen = false
    @Published var settings: [String: Any] = [:]
    @Published var vault: [String: Any] = [:]
    @Published var files: [[String: Any]] = [] { didSet { parseFiles() } }
    /// `files` parsed once per load: the Notes list filters, sorts and draws these, never the dictionaries.
    private(set) var items: [NoteItem] = []
    private(set) var itemAt: [String: Int] = [:]
    private(set) var reviewFiles: [[String: Any]] = []
    func item(_ path: String) -> NoteItem? { itemAt[path].map { items[$0] } }
    private func parseFiles() {
        items = files.map(NoteItem.init)
        itemAt = Dictionary(items.indices.map { (items[$0].path, $0) }, uniquingKeysWith: { first, _ in first })
        reviewFiles = reviewable(files)
    }
    @Published var vaultSource = ""
    @Published var vaultFilter = "mine"
    /// The open note; its text is parsed once here, not on every redraw of the page.
    @Published var note: [String: Any] = [:] { didSet { noteDoc = MarkdownDoc(bodyWithoutTitle(note)) } }
    private(set) var noteDoc = MarkdownDoc("")
    @Published var backlinks: [String] = []
    /// Maps already drawn this session, by source and folders, so coming back to the map is instant.
    var maps: [String: (data: MapData, raw: NSDictionary, at: Date)] = [:]
    @Published var graphSource = ""
    @Published var harvest: [String: Any] = [:]
    @Published var assistants: [String: Any] = [:]
    @Published var onboarding = false
    @Published var onboardingStep = 0
    @Published var showGuide = false
    @Published var showNewNote = false
    // Back/forward through opened notes: (source, path).
    @Published var history: [(String, String)] = []
    @Published var historyIndex = -1
    private var noteToken = 0
    private var lastJob = ""  // state and start time of the job last seen
    @Published var trello: [String: Any] = [:]
    private var trelloAsked = Date.distantPast
    /// The owner's open Trello cards: Carry answers from its cache at once and fetches them
    /// again in the background, so asking every minute costs nothing.
    func loadTrello() {
        trelloAsked = Date()
        run("trello", clearError: false, quiet: true) { value in if !same(value, self.trello) { self.trello = value } }
    }
    /// Who signed in on this Mac (`profile` is null until someone does), the names the team notes
    /// use, and whether Trello is connected.
    @Published var profile: [String: Any] = [:]
    @Published var showLogin = false
    @Published var loginStep = 0
    var me: [String: Any] { profile["profile"] as? [String: Any] ?? [:] }
    var signedIn: Bool { !me.isEmpty }
    var trelloConnected: Bool { profile["trello_connected"] as? Bool == true }
    var trelloRevoked: Bool { profile["trello_revoked"] as? Bool == true }
    /// Sign-in is for a team: with only their own notes nobody is asked for a company mail.
    var teamConnected: Bool { profile["team_connected"] as? Bool == true }
    func loadProfile() {
        run("profile", clearError: false, quiet: true) { value in
            if !same(value, self.profile) { self.profile = value }
            // Offered once on a Mac set up before sign-in existed; afterwards from the profile button.
            if !(value["profile"] is [String: Any]) && value["team_connected"] as? Bool == true && !self.onboarding
                && !UserDefaults.standard.bool(forKey: "loginOffered") {
                UserDefaults.standard.set(true, forKey: "loginOffered")
                self.signIn()
            }
        }
    }
    func signIn(step: Int = 0) { loginStep = step; showLogin = true }
    /// The one-click Trello connection: Carry opens Trello's page in the browser and waits for the
    /// person's permission to come back to this Mac. Shown by TrelloConnect, polled by `tick`.
    @Published var trelloLogin: [String: Any] = [:]
    var trelloKeyKnown: Bool { profile["trello_key_known"] as? Bool == true }
    var trelloWaiting: Bool { ["waiting", "checking"].contains(str(trelloLogin, "state")) }
    func connectTrello() {
        request("trello_login", ["language": Lang.code == "tr" ? "tr" : "en"], clearError: false, quiet: true, orElse: { e in
            self.trelloLogin = ["state": "failed", "error": (e as? UIError)?.message ?? e.localizedDescription]
        }) { value in
            self.trelloLogin = value
            self.openTrelloPage()
        }
    }
    func openTrelloPage() { if let url = URL(string: str(trelloLogin, "authorize_url", "")) { NSWorkspace.shared.open(url) } }
    func cancelTrello() { run("trello_login_cancel", clearError: false, quiet: true) { self.trelloLogin = $0 } }
    /// İşleriniz: the signed-in person's work from Trello, the team notes and accepted chat items.
    @Published var work: [String: Any] = [:]
    func loadWork() {
        run("work", clearError: false, quiet: true) { value in if !same(value, self.work) { self.work = value } }
        loadSuggestions()  // made from the same cards and accepted items, so they change together
    }
    /// Suggestions: work Carry can prepare, each started with one click and run by the owner's
    /// assistant apart from the app (`suggestions`, `job_*`). A started one is a task (`thread_*`).
    @Published var suggestions: [String: Any] = [:]
    @Published var jobErrors: [String: String] = [:]   // suggestion id: why Start was refused
    @Published var jobStarting = ""
    var suggestionItems: [[String: Any]] { suggestions["items"] as? [[String: Any]] ?? [] }
    /// The run that is queued or running now; there is at most one.
    var activeJob: String? {
        suggestionItems.compactMap { $0["run"] as? [String: Any] }.first { ["queued", "running"].contains(str($0, "status", "")) }.map { str($0, "id", "") }
    }
    func loadSuggestions() { run("suggestions", clearError: false, quiet: true) { value in if !same(value, self.suggestions) { self.suggestions = value } } }
    func startJob(_ s: [String: Any]) {
        let id = str(s, "id", "")
        guard jobStarting.isEmpty else { return }
        jobStarting = id
        request("job_start", ["suggestion": id, "version": str(s, "version", "")], clearError: false, quiet: true, orElse: { e in
            self.jobStarting = ""
            self.jobErrors[id] = (e as? UIError)?.message ?? e.localizedDescription
            self.loadSuggestions()
        }) { value in
            self.jobStarting = ""
            self.jobErrors[id] = nil
            self.loadSuggestions()
            self.openThread(str(value, "thread", ""))   // straight to the task and its draft
        }
    }
    func stopJob(_ run: String) { self.run("job_cancel", ["run": run], clearError: false, quiet: true) { _ in self.loadSuggestions() } }
    /// Tasks: every suggestion the owner started, with its drafts and its talk with the assistant.
    /// What the owner typed and which draft they look at are kept for each task, so moving to
    /// another task and back loses neither.
    @Published var threads: [String: Any] = [:]
    @Published var threadFilter = "all"
    @Published var threadQuery = ""
    @Published var selectedIdea = ""
    @Published var selectedThread = ""
    var pendingIdeas: [[String: Any]] {
        suggestionItems.filter { str($0, "thread", "").isEmpty && ($0["run"] as? [String: Any] ?? [:]).isEmpty }
    }
    func previewIdea(_ id: String) {
        selectedThread = ""; thread = [:]; comparison = [:]; showSources = false
        selectedIdea = id
    }
    @Published var thread: [String: Any] = [:]
    @Published var drafts: [String: String] = [:]
    @Published var pickedVersion: [String: Int] = [:]
    @Published var sendErrors: [String: String] = [:]
    @Published var sending = ""
    @Published var comparison: [String: Any] = [:]
    @Published var showSources = false
    @Published var talkLimit = 50
    private var threadsAsked = Date.distantPast
    private var startApplied = false
    private var pendingSends: [String: (text: String, id: String)] = [:]
    var threadRows: [[String: Any]] { threads["threads"] as? [[String: Any]] ?? [] }
    var waitingThreads: Int { Int(num(threads, "waiting")) }
    func loadThreads() {
        threadsAsked = Date()
        let filter = threadFilter, query = threadQuery
        run("thread_list", ["show": filter, "query": query, "limit": 200], clearError: false, quiet: true) { value in
            guard filter == self.threadFilter, query == self.threadQuery else { return }   // an answer to an older question
            if !same(value, self.threads) { self.threads = value }
        }
    }
    /// Open a task's page. Another task finishing never moves the owner here: only they do.
    func openThread(_ id: String) {
        guard !id.isEmpty else { return }
        selectedIdea = ""
        if id != selectedThread { showSources = false; thread = [:]; comparison = [:]; talkLimit = 50 }
        selectedThread = id; page = "Tasks"
        loadThread(); loadThreads()
    }
    func loadThread(markRead: Bool = true) {
        let id = selectedThread
        guard !id.isEmpty else { return }
        run("thread_get", ["thread": id, "limit": talkLimit, "mark_read": markRead], clearError: false, quiet: true) { value in self.showThread(value, id) }
    }
    /// Every answer says which task it is for; one that arrives after the owner moved on is dropped.
    private func showThread(_ value: [String: Any], _ id: String) {
        guard id == selectedThread, str(value, "id", "") == id else { return }
        if !same(value, thread) { thread = value }
    }
    var threadActive: Bool { ["queued", "running"].contains(str(thread, "state", "")) }
    /// The draft the owner looks at in this task: the one they picked, else the current one.
    func shownVersion(_ t: [String: Any]) -> Int { pickedVersion[str(t, "id", "")] ?? Int(num(t, "active_version")) }
    func sendMessage() {
        let id = selectedThread, text = (drafts[id] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty, !text.isEmpty, sending.isEmpty else { return }
        sending = id
        // One id for one message: sent again after a lost answer, it is the same message and runs once.
        let pending = pendingSends[id].flatMap { $0.text == text ? $0.id : nil } ?? UUID().uuidString
        pendingSends[id] = (text, pending)
        var fields: [String: Any] = ["thread": id, "text": text, "client_id": pending]
        if !(thread["versions"] as? [[String: Any]] ?? []).isEmpty { fields["version"] = shownVersion(thread) }
        request("thread_send", fields, clearError: false, quiet: true, orElse: { e in
            // Not sent: what was typed stays where it is, with the reason under it.
            self.sending = ""
            self.sendErrors[id] = (e as? UIError)?.message ?? e.localizedDescription
        }) { _ in
            self.sending = ""
            self.sendErrors[id] = nil
            self.pendingSends[id] = nil
            if (self.drafts[id] ?? "").trimmingCharacters(in: .whitespacesAndNewlines) == text { self.drafts[id] = "" }   // cleared only once it is recorded
            self.pickedVersion[id] = nil
            self.loadThread(); self.loadThreads(); self.loadSuggestions()
        }
    }
    func stopThread() {
        let id = selectedThread, run = str(thread["run"] as? [String: Any] ?? [:], "id", "")
        guard !run.isEmpty else { return }
        self.run("job_cancel", ["run": run], clearError: false, quiet: true) { _ in if id == self.selectedThread { self.loadThread() }; self.loadThreads(); self.loadSuggestions() }
    }
    private func threadAction(_ action: String, _ fields: [String: Any], then: (() -> Void)? = nil) {
        let id = selectedThread
        var all = fields; all["thread"] = id
        request(action, all, clearError: false, quiet: true, orElse: { e in self.sendErrors[id] = (e as? UIError)?.message ?? e.localizedDescription }) { value in
            self.sendErrors[id] = nil
            self.showThread(value, id); self.loadThreads(); self.loadSuggestions(); then?()
        }
    }
    func archiveThread(_ archived: Bool) { threadAction("thread_archive", ["archived": archived]) }
    func recheckSources() { threadAction("thread_recheck", [:]) }
    func restoreVersion(_ number: Int) { let id = selectedThread; threadAction("version_restore", ["version": number]) { self.pickedVersion[id] = nil; self.comparison = [:] } }
    func saveVersion(_ text: String, from number: Int, then: @escaping () -> Void) {
        let id = selectedThread
        threadAction("version_save", ["version": number, "text": text]) { self.pickedVersion[id] = nil; then() }
    }
    func compareVersions(_ older: Int, _ newer: Int) {
        let id = selectedThread
        run("version_compare", ["thread": id, "older": older, "newer": newer], clearError: false, quiet: true) { value in if id == self.selectedThread { self.comparison = value } }
    }
    func snoozeSuggestion(_ s: [String: Any]) {
        run("suggestion_snooze", ["suggestion": str(s, "id", "")], clearError: false, quiet: true) { self.suggestions = $0 }
    }
    func hideSuggestion(_ s: [String: Any]) {
        run("suggestion_hide", ["suggestion": str(s, "id", ""), "version": str(s, "version", "")], clearError: false, quiet: true) { self.suggestions = $0 }
    }
    /// Turned down with a reason: "done", "not_mine" or "less" (less of this kind). Only the reason is kept.
    func declineSuggestion(_ s: [String: Any], _ reason: String) {
        run("suggestion_feedback", ["suggestion": str(s, "id", ""), "version": str(s, "version", ""), "reason": reason], clearError: false, quiet: true) { self.suggestions = $0 }
    }
    /// Edit: the suggestion whose draft the owner is shaping, and why saving was refused.
    @Published var editingSuggestion: [String: Any] = [:]
    @Published var editError = ""
    func saveSuggestionOptions(_ s: [String: Any], _ options: [String: Any]) {
        request("suggestion_edit", ["suggestion": str(s, "id", ""), "options": options], clearError: false, quiet: true, orElse: { e in
            self.editError = (e as? UIError)?.message ?? e.localizedDescription
        }) { value in
            self.suggestions = value; self.editingSuggestion = [:]; self.editError = ""
        }
    }
    /// The owner's assistant reads short passages of changed projects only when this is on.
    var suggestionSettings: [String: Any] { suggestions["settings"] as? [String: Any] ?? [:] }
    var modelDiscovery: Bool { suggestionSettings["model_discovery"] as? Bool == true }
    func setModelDiscovery(_ on: Bool) {
        run("suggestion_settings", ["model_discovery": on], clearError: false, quiet: true) { self.suggestions = $0; if on { self.discoverSuggestions() } }
    }
    func resetSuggestionPreferences() {
        run("suggestion_preferences_reset", clearError: false, quiet: true) { self.suggestions = $0; self.notice = T("Suggestion preferences were reset.", "Öneri tercihleri sıfırlandı.") }
    }
    /// Asked on launch, on a new day and after a Review decision, never on a redraw: the core
    /// starts a reading only when it is allowed and something changed since the last one.
    private var suggestionDay = Calendar.current.startOfDay(for: Date())
    func discoverSuggestions() { run("suggestions_discover", clearError: false, quiet: true) { _ in } }
    /// Projects: the owner's effort notes as the core reads them; asked again every minute while the page is open.
    @Published var efforts: [String: Any] = [:]
    private var effortsAsked = Date.distantPast
    func loadEfforts() {
        effortsAsked = Date()
        run("efforts", clearError: false, quiet: true) { value in if !same(value, self.efforts) { self.efforts = value } }
    }
    /// After the profile or Trello changed: everything that depends on who is signed in.
    func profileChanged(_ value: [String: Any]) { profile = value; loadTrello(); loadWork() }
    func tick() {
        guard !workspace.isEmpty, !busy else { return }
        if Date().timeIntervalSince(trelloAsked) > 60 { loadTrello(); loadWork() }
        // A new day: due days and snoozes moved, and the assistant may look at what changed, once.
        let today = Calendar.current.startOfDay(for: Date())
        if today != suggestionDay { suggestionDay = today; loadSuggestions(); discoverSuggestions() }
        if page == "Projects" && Date().timeIntervalSince(effortsAsked) > 60 { loadEfforts() }
        // Only what a run reported: a light question about that run alone, so Stop is never kept
        // waiting; when it ends, the card and the task are read again, once.
        let own = threadActive ? str(thread["run"] as? [String: Any] ?? [:], "id", "") : ""
        for job in Set([activeJob ?? "", own]) where !job.isEmpty {
            run("job_status", ["run": job], clearError: false, quiet: true) { value in
                if !["queued", "running"].contains(str(value, "status", "")) { self.loadSuggestions(); self.loadThreads(); self.loadThread() }
            }
        }
        // The task list while it is on screen or something runs; otherwise once a minute, for the count in the sidebar.
        let running = threadRows.contains { ["queued", "running"].contains(str($0, "state", "")) }
        if (page == "Tasks" && (running || Date().timeIntervalSince(threadsAsked) > 10)) || Date().timeIntervalSince(threadsAsked) > 60 { loadThreads() }

        if trelloWaiting {
            run("trello_login_status", clearError: false, quiet: true) { value in
                if !same(value, self.trelloLogin) { self.trelloLogin = value }
                guard str(value, "state") == "connected" else { return }
                self.showLogin = false
                self.notice = T("Trello is connected. Your open cards show on Home.", "Trello bağlandı. Açık kartlarınız ana sayfada görünüyor.")
                self.run("profile", clearError: false, quiet: true) { self.profileChanged($0) }
            }
        }
        if ["starting", "waiting_for_browser"].contains(str(githubLogin, "state")) {
            run("github_login_status", clearError: false, quiet: true) { value in
                self.githubLogin = value
                if str(value, "state") == "connected" { self.loadRepositories() }
            }
        } else if harvest["running"] as? Bool == true {
            run("harvest_status", clearError: false, quiet: true) { value in
                if !same(value, self.harvest) { self.harvest = value }
                if value["running"] as? Bool != true {
                    let code = value["exit_code"] as? Int
                    let drafts = (value["drafts"] as? [String] ?? []).count
                    if let code, code != 0 { self.notice = L("Harvest stopped with an error. See the log on the Harvest tab.") }
                    else if drafts > 0 { self.notice = T("\(drafts) new draft(s) from your chats. Go through them on the Review page.", "Sohbetlerinizden \(drafts) yeni taslak çıktı. İncele sayfasında gözden geçirebilirsiniz.") }
                    else { self.notice = T("No new drafts: there were no new chats with something worth keeping.", "Yeni taslak çıkmadı: saklanmaya değer bir şey içeren yeni sohbet yoktu.") }
                    self.loadVault()
                }
            }
        } else {
            run("maintenance_status", clearError: false, quiet: true) { value in
                // Every assignment redraws the whole window, so an unchanged status (nearly
                // every tick) is not assigned: redrawing every two seconds made scrolling stutter.
                let banner = Model.showsBanner(value)
                if banner != self.bannerShown || !same(value, self.job) { self.job = value; self.bannerShown = banner }
                let seen = str(value, "state") + str(value, "started_at", "")
                if self.lastJob != seen && Model.reloads(after: value) { self.refresh() }
                self.lastJob = seen
            }
        }
    }
    /// A job that ended reloads the window, except the automatic check that found the index
    /// fresh: it runs every minute, and reloading after it made the page jump each time.
    static func reloads(after job: [String: Any]) -> Bool {
        str(job, "state") != "running"
            && !(str(job, "action", "") == "maintain" && str(job["result"] as? [String: Any] ?? [:], "status", "") == "fresh")
    }
    /// Whether the status bar shows a running job. The automatic check usually ends within a
    /// second, so it shows after three: at once it flickered every minute.
    var jobShown: Bool { Model.showsBanner(job) }
    private var bannerShown = false
    static func showsBanner(_ job: [String: Any]) -> Bool {
        str(job, "state") == "running"
            && (str(job, "action", "") != "maintain" || Date().timeIntervalSince1970 - num(job, "started_at") >= 3)
    }
    /// What the status bar says about it. Jobs that read the sources say so in plain words
    /// instead of their stage ("Queued", "Indexing").
    var jobText: String {
        var text = ["maintain", "index", "github_sync"].contains(str(job, "action", "maintain")) ? T("Updating vaults", "Vault'lar güncelleniyor")
            : L(str(job, "stage", "Preparing").replacingOccurrences(of: "_", with: " ").capitalized)
        if let done = job["completed"] as? Double, let total = job["total"] as? Double, total > 0 { text += " \(Int(done / total * 100))%" }
        return text
    }
    func loadRepositories(page: Int = 1) {
        run("github_repositories", ["page": page]) { value in
            let found = value["repositories"] as? [[String: Any]] ?? []
            self.repositories = page == 1 ? found : self.repositories + found
            self.nextRepositoryPage = value["next_page"] as? Int
            self.githubAccount = "GitHub connected"
        }
    }
    var sources: [[String: Any]] { snapshot["workspace"] as? [String: Any] == nil ? [] : (snapshot["workspace"] as! [String: Any])["sources"] as? [[String: Any]] ?? [] }
    var localSources: [[String: Any]] { sources.filter { ($0["github"] as? [String: Any])?.isEmpty != false } }
    /// Sources the Notes page can show: local folders, and GitHub sources once their read-only copy exists.
    var browsableSources: [[String: Any]] { sources.filter { ($0["github"] as? [String: Any])?.isEmpty != false || $0["root_available"] as? Bool != false } }
    /// A GitHub source is a copy replaced on every sync, and a team clone is the team's, so the app only reads both.
    func isReadOnly(_ sid: String) -> Bool { isGitHub(sid) || isTeam(sid) }
    func isGitHub(_ sid: String) -> Bool { (sources.first { str($0, "source_id") == sid }?["github"] as? [String: Any])?.isEmpty == false }
    func isTeam(_ sid: String) -> Bool { sources.first { str($0, "source_id") == sid }.map { str($0, "scope") == "team" } ?? false }
    func sourceLabel(_ source: [String: Any]) -> String {
        (source["github"] as? [String: Any])?.isEmpty == false ? str(source, "source_id") + " (GitHub)" : URL(fileURLWithPath: str(source, "root")).lastPathComponent
    }
    func sourceLabel(id sid: String) -> String { sources.first { str($0, "source_id") == sid }.map { sourceLabel($0) } ?? sid }
    /// The vault drafts are reviewed in: a GitHub source picked on the Notes page is left for the default one.
    func leaveReadOnlyVault() {
        guard isReadOnly(vaultSource) else { return }
        let fallback = str(settings, "default_vault", "")
        if !fallback.isEmpty && !isReadOnly(fallback) { switchVault(fallback) }
    }
    var activity: [[String: Any]] { (snapshot["activity"] as? [[String: Any]] ?? []).sorted { str($0,"updated") > str($1,"updated") } }
    var adapters: [[String: Any]] { (snapshot["capture"] as? [String: Any])?["adapters"] as? [[String: Any]] ?? [] }
    var connections: [[String: Any]] { snapshot["connections"] as? [[String: Any]] ?? [] }
    var pendingReview: Int { Int(str(snapshot["review"] as? [String: Any] ?? [:], "pending", "0")) ?? 0 }
    var vaultFields: [String: Any] { vaultSource.isEmpty ? [:] : ["source_id": vaultSource] }
    /// `quiet` requests (polling, browsing) neither lock the window nor wait for a busy one.
    func run(_ action: String, _ fields: [String: Any] = [:], clearError: Bool = true, quiet: Bool = false, then: (([String: Any]) -> Void)? = nil) {
        request(action, fields, clearError: clearError, quiet: quiet, orElse: nil, then: then)
    }
    /// `run` with a failure handler in place of the error banner.
    func request(_ action: String, _ fields: [String: Any], clearError: Bool, quiet: Bool, orElse: ((Error) -> Void)?, then: (([String: Any]) -> Void)?) {
        if !quiet { guard !busy else { return }; busy = true }
        if clearError { error = "" }
        var request = fields
        let asked = workspace
        request["action"] = action; request["workspace"] = asked
        AppDelegate.worker.call(request) { result in
            DispatchQueue.main.async {
                if !quiet { self.busy = false }
                guard self.workspace == asked else { return }
                switch result {
                case .success(let value): then?(value)
                case .failure(let e): if let orElse { orElse(e) } else { self.error = e.localizedDescription }
                }
            }
        }
    }
    func refresh() {
        guard !workspace.isEmpty else { onboarding = true; return }
        request("snapshot", [:], clearError: true, quiet: false, orElse: { e in
            if ["workspace_not_initialized", "workspace_config_unreadable"].contains((e as? UIError)?.message ?? "") { self.snapshot = [:]; self.onboarding = true }
            else { self.error = e.localizedDescription }
        }) {
            self.snapshot = $0
            if self.sources.isEmpty { self.onboarding = true }
            self.loadAssistants()
            self.loadSettings(); self.loadVault(); self.reloadNote(); self.loadTrello(); self.loadProfile(); self.loadWork(); self.discoverSuggestions(); self.loadThreads()
            if self.page == "Tasks" { self.loadThread() }
            // For trying a build: open on a page, and on one task, once the workspace is read
            // (the sidebar takes its first row as selected while the window is still being laid out).
            if !self.startApplied {
                self.startApplied = true
                let env = ProcessInfo.processInfo.environment
                if let start = env["CARRY_START_PAGE"] { self.page = start }
                if let task = env["CARRY_START_THREAD"] { self.openThread(task) }
            }
            if self.page == "Projects" { self.loadEfforts() }
            self.run("harvest_status", clearError: false, quiet: true) { self.harvest = $0 }
            if ProcessInfo.processInfo.environment["CARRY_MEASURE_STARTUP"] == "1" { print("carry_workspace_ready"); fflush(stdout) }
        }
    }
    static var defaultWorkspace: String {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Carry").path
    }
    var notesRoot: String { str(vault, "root", str(assistants, "root", "")) }
    func loadAssistants() { run("assistants", clearError: false, quiet: true) { self.assistants = $0 } }
    func startOnboarding() { onboardingStep = 0; onboarding = true }
    func finishOnboarding() { onboarding = false; page = "Overview"; UserDefaults.standard.set(true, forKey: "onboarded"); refresh() }
    /// First run: Carry's settings folder is created in Application Support without asking;
    /// people only choose where their notes live.
    func prepareWorkspace(_ done: @escaping () -> Void) {
        if !workspace.isEmpty && !snapshot.isEmpty { done(); return }
        let path = workspace.isEmpty ? Model.defaultWorkspace : workspace
        try? FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        workspace = path
        request("initialize", [:], clearError: true, quiet: false, orElse: { e in
            if (e as? UIError)?.message == "workspace_already_initialized" { self.run("snapshot") { self.snapshot = $0; self.persistWorkspace(); done() } }
            else { self.error = e.localizedDescription }
        }, then: { value in self.snapshot = value; self.persistWorkspace(); done() })
    }
    func persistWorkspace() {
        if ProcessInfo.processInfo.environment["CARRY_DESKTOP_WORKSPACE"] == nil { UserDefaults.standard.set(workspace, forKey: "workspace") }
    }
    func loadSettings() {
        run("settings", clearError: false, quiet: true) { value in
            self.settings = value
            if self.vaultSource.isEmpty { self.vaultSource = str(value, "default_vault", "") }
        }
    }
    func loadVault() {
        guard !localSources.isEmpty else { vault = [:]; files = []; return }
        // A reply for a source the user has since left is dropped; before the default vault
        // is known (empty selection) any reply is the default's.
        let current: ([String: Any]) -> Bool = { self.vaultSource.isEmpty || self.vaultSource == str($0, "source_id", "") }
        run("vault_overview", vaultFields, clearError: false, quiet: true) { value in if current(value) && !same(value, self.vault) { self.vault = value } }
        run("vault_browse", vaultFields, clearError: false, quiet: true) { value in
            let files = value["files"] as? [[String: Any]] ?? []
            if current(value) && !NSArray(array: files).isEqual(to: self.files) { self.files = files }
        }
    }
    /// Shows another source in Vault: the open note and its list belong to the old one.
    func switchVault(_ sid: String) {
        guard sid != vaultSource else { return }
        vaultSource = sid; closeNote(); files = []; vault = [:]; loadVault()
    }
    var noteSource: String { str(note, "source_id", vaultSource) }
    /// Opens a note of `source` (the current vault by default). Responses that arrive after
    /// the user has moved on to another note or source are dropped.
    func openNote(_ path: String, source: String? = nil, record: Bool = true) {
        let sid = source ?? vaultSource
        if !["Review", "Meetings"].contains(page) { page = "Vault" }
        if !sid.isEmpty && sid != vaultSource { vaultSource = sid; files = []; vault = [:]; loadVault() }
        noteToken += 1
        let token = noteToken
        var fields: [String: Any] = ["path": path]
        if !sid.isEmpty { fields["source_id"] = sid }
        run("vault_note", fields, quiet: true) { value in
            guard token == self.noteToken else { return }
            self.note = value; self.backlinks = []
            if record {
                if self.historyIndex < self.history.count - 1 { self.history.removeSubrange((self.historyIndex + 1)...) }
                self.history.append((sid, path)); self.historyIndex = self.history.count - 1
            }
            self.run("vault_backlinks", fields, clearError: false, quiet: true) { links in
                guard token == self.noteToken else { return }
                self.backlinks = links["backlinks"] as? [String] ?? []
            }
        }
    }
    /// A [[link]] from the open note, or from the note `from` in `source` (a line on Home names its own).
    func followLink(_ target: String, source: String? = nil, from: String? = nil) {
        let sid = source ?? noteSource, from = from ?? str(note, "path", ""), token = noteToken
        var fields: [String: Any] = ["target": target, "from": from]
        if !sid.isEmpty { fields["source_id"] = sid }
        run("vault_resolve", fields, quiet: true) { value in
            guard token == self.noteToken else { return }  // the user opened something else meanwhile
            self.openNote(str(value, "path"), source: sid)
        }
    }
    var canGoBack: Bool { historyIndex > 0 }
    var canGoForward: Bool { historyIndex >= 0 && historyIndex < history.count - 1 }
    func goBack() { guard canGoBack else { return }; historyIndex -= 1; openNote(history[historyIndex].1, source: history[historyIndex].0, record: false) }
    func goForward() { guard canGoForward else { return }; historyIndex += 1; openNote(history[historyIndex].1, source: history[historyIndex].0, record: false) }
    func closeNote() { noteToken += 1; note = [:]; backlinks = [] }
    /// Re-reads the open note after a refresh; a note deleted in the editor closes with a notice.
    func reloadNote() {
        guard !note.isEmpty else { return }
        let path = str(note, "path"), sid = noteSource
        noteToken += 1
        let token = noteToken
        request("vault_note", ["path": path, "source_id": sid], clearError: false, quiet: true, orElse: { e in
            guard token == self.noteToken else { return }
            // Only a missing file closes the view; other failures keep the preview and say why.
            if (e as? UIError)?.message == "source_file_missing" { self.closeNote(); self.notice = L("The open note was moved or deleted outside Carry, so it was closed.") }
            else { self.error = e.localizedDescription }
        }, then: { value in
            guard token == self.noteToken, !same(value, self.note) else { return }
            self.note = value
        })
    }
    /// Approve several drafts; the summary says how many were skipped and why.
    func approveMany(_ paths: [String], then: (() -> Void)? = nil) {
        guard !paths.isEmpty else { return }
        run("note_approve_many", vaultFields.merging(["paths": paths]) { $1 }) { value in
            let approved = (value["approved"] as? [String] ?? []).count
            let skipped = value["skipped"] as? [[String: Any]] ?? []
            let locked = skipped.filter { str($0, "reason") == "locked" }.count
            let raw = skipped.filter { str($0, "reason") == "raw" }.count
            var parts = [T("\(approved) draft(s) approved.", "\(approved) taslak onaylandı.")]
            if locked > 0 { parts.append(T("\(locked) locked note(s) left as they are.", "\(locked) kilitli not olduğu gibi bırakıldı.")) }
            if raw > 0 { parts.append(T("\(raw) raw record(s) (chat logs, clips) are not approved; they stay as source material.", "\(raw) ham kayıt (sohbet kaydı, kırpıntı) onaylanmaz; kaynak malzeme olarak kalır.")) }
            let other = skipped.count - locked - raw
            if other > 0 { parts.append(T("\(other) could not be approved.", "\(other) tanesi onaylanamadı.")) }
            self.notice = parts.joined(separator: " ")
            self.loadVault(); self.reloadNote(); then?()
        }
    }
    /// The draft after `path` in its own list (newest first): the review queue for an inbox draft,
    /// every approvable draft otherwise.
    func nextDraft(after path: String) -> String? {
        let inQueue = files.first { str($0, "path") == path }?["review"] as? Bool == true
        let drafts = files.filter { $0[inQueue ? "review" : "approvable"] as? Bool == true }
            .sorted { num($0, "modified") > num($1, "modified") }.map { str($0, "path") }
        guard let i = drafts.firstIndex(of: path) else { return drafts.first { $0 != path } }
        return drafts.dropFirst(i + 1).first ?? drafts.prefix(i).first
    }
    /// Show what a Review decision did, with Undo while that notice is up.
    func decided(_ result: [String: Any], path: String, source: String, notice: String) {
        self.notice = notice
        let id = str(result, "undo", "")
        undoable = id.isEmpty ? [:] : ["path": path, "source_id": source, "undo": id, "notice": notice]
        reviewChanged += 1
    }
    func undoDecision() {
        let it = undoable
        undoable = [:]
        request("digest_undo", ["path": str(it, "path"), "source_id": str(it, "source_id"), "undo": str(it, "undo")], clearError: true, quiet: false, orElse: nil) { _ in
            self.loadVault(); self.loadWork()
            self.digestEpoch += 1; self.reviewChanged += 1
            self.openNote(str(it, "path"))
            self.notice = T("Taken back. The item waits for your answer again.", "Geri alındı. Madde yeniden cevabınızı bekliyor.")
        }
    }
    func startHarvest() {
        run("harvest_now") { value in
            self.harvest = value
            self.notice = value["started"] as? Bool == false ? L("A harvest is already running.") : L("Harvest started in the background. New drafts appear in the inbox (+/).")
        }
    }
    func showVault(_ filter: String) { vaultFilter = filter == "all" ? "mine" : filter; page = "Vault" }
    var ownNotes: Int { Int(str(vault, "total", "0")) ?? 0 }
    var anyAssistantConnected: Bool { ["claude", "codex"].contains { (assistants[$0] as? [String: Any])?["connected"] as? Bool == true } }
    func chooseWorkspace(create: Bool) {
        guard let path = folder(create ? L("Choose or create a separate folder for Carry’s index and settings") : L("Open a Carry workspace folder")) else { return }
        workspace = path; snapshot = [:]; review = [:]; preview = [:]; localTest = "Not tested"
        settings = [:]; vault = [:]; files = []; closeNote(); vaultSource = ""; history = []; historyIndex = -1; harvest = [:]
        let loaded: ([String: Any]) -> Void = { value in
            if ProcessInfo.processInfo.environment["CARRY_DESKTOP_WORKSPACE"] == nil { UserDefaults.standard.set(path, forKey: "workspace") }
            self.snapshot = value; self.refresh()
        }
        run(create ? "initialize" : "snapshot", then: loaded)
    }
    func openSource(_ sid: String, _ path: String) {
        run("source", ["source_id": sid, "path": path]) { value in
            if let path = value["path"] as? String, !NSWorkspace.shared.open(URL(fileURLWithPath: path)) { self.error = L("No application could open this Markdown file. Choose a Markdown editor in Finder.") }
        }
    }
    func inspect(_ record: [String: Any]) {
        review = [:]
        run("review", ["record_id": str(record,"record_id")]) { self.review = $0 }
    }
    func finish(_ action: String) {
        run(action, ["record_id": str(review,"record_id"), "revision": review["revision"] ?? 0, "review_token": str(review,"review_token")]) { value in
            self.notice = str(value,"status", str(value,"state"))
            self.review = [:]; self.refresh()
        }
    }
}

var busyNotice: String { L("Carry is finishing another background task (indexing or a download). Nothing was started; try again when the progress bar disappears.") }

func str(_ value: [String: Any], _ key: String, _ fallback: String = "—") -> String {
    guard let item = value[key], !(item is NSNull) else { return fallback }
    return String(describing: item)
}
func num(_ value: [String: Any], _ key: String, _ fallback: Double = 0) -> Double {
    if let n = value[key] as? NSNumber { return n.doubleValue }
    return Double(str(value, key, "")) ?? fallback
}
/// Core replies are JSON, so Foundation's equality compares them in full.
func same(_ a: [String: Any], _ b: [String: Any]) -> Bool { NSDictionary(dictionary: a).isEqual(to: b) }
func pretty(_ value: Any) -> String {
    guard JSONSerialization.isValidJSONObject(value), let data = try? JSONSerialization.data(withJSONObject: value, options: [.prettyPrinted, .sortedKeys]), let text = String(data: data, encoding: .utf8) else { return "—" }
    return text
}
private var agoFormatters: [String: RelativeDateTimeFormatter] = [:]
func ago(_ timestamp: Double) -> String {
    // One formatter per language: making one for every row of a long list was slow.
    let key = Lang.locale.identifier
    let f = agoFormatters[key] ?? { let f = RelativeDateTimeFormatter(); f.unitsStyle = .abbreviated; f.locale = Lang.locale; agoFormatters[key] = f; return f }()
    return f.localizedString(for: Date(timeIntervalSince1970: timestamp), relativeTo: Date())
}
@MainActor func folder(_ title: String) -> String? {
    let panel = NSOpenPanel()
    panel.message = title; panel.canChooseDirectories = true; panel.canChooseFiles = false
    panel.canCreateDirectories = true; panel.allowsMultipleSelection = false
    return panel.runModal() == .OK ? panel.url?.path : nil
}
func obsidianURL(_ absolute: String) -> URL? {
    var allowed = CharacterSet.alphanumerics; allowed.insert(charactersIn: "-._~/")
    guard let path = absolute.addingPercentEncoding(withAllowedCharacters: allowed) else { return nil }
    return URL(string: "obsidian://open?path=" + path)
}
var obsidianInstalled: Bool { NSWorkspace.shared.urlForApplication(toOpen: URL(string: "obsidian://open")!) != nil }

// MARK: - Markdown

/// Inline Markdown with Obsidian [[links]] turned into in-app links (carry-note:target).
let wikiLinkPattern = try? NSRegularExpression(pattern: #"!?\[\[([^\]|#]+)(#[^\]|]*)?(?:\|([^\]]*))?\]\]"#)
func inline(_ text: String) -> AttributedString {
    var s = text
    if text.contains("[["), let re = wikiLinkPattern {
        let ns = s as NSString
        var out = "", last = 0
        for m in re.matches(in: s, range: NSRange(location: 0, length: ns.length)) {
            out += ns.substring(with: NSRange(location: last, length: m.range.location - last))
            let target = ns.substring(with: m.range(at: 1)).trimmingCharacters(in: .whitespaces)
            let alias = m.range(at: 3).location != NSNotFound ? ns.substring(with: m.range(at: 3)) : target
            let encoded = target.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? target
            out += "[" + alias.replacingOccurrences(of: "]", with: "") + "](carry-note:" + encoded + ")"
            last = m.range.location + m.range.length
        }
        out += ns.substring(from: last)
        s = out
    }
    return (try? AttributedString(markdown: s, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(text)
}

enum MDKind { case heading(Int), paragraph, bullet(Int, String), quote, code, rule }
struct MDBlock { let kind: MDKind; let text: String }

func markdownBlocks(_ text: String) -> [MDBlock] {
    var blocks: [MDBlock] = [], paragraph: [String] = [], code: [String]? = nil, table: [String] = []
    func flush() {
        if !paragraph.isEmpty { blocks.append(MDBlock(kind: .paragraph, text: paragraph.joined(separator: "\n"))); paragraph = [] }
        if !table.isEmpty { blocks.append(MDBlock(kind: .code, text: table.joined(separator: "\n"))); table = [] }
    }
    for line in text.components(separatedBy: "\n") {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        if trimmed.hasPrefix("```") {
            if let c = code { blocks.append(MDBlock(kind: .code, text: c.joined(separator: "\n"))); code = nil } else { flush(); code = [] }
            continue
        }
        if code != nil { code!.append(line); continue }
        if trimmed.hasPrefix("|") { if !paragraph.isEmpty { let t = table; table = []; flush(); table = t }; table.append(line); continue }
        if !table.isEmpty { flush() }
        if trimmed.isEmpty { flush(); continue }
        if trimmed == "---" || trimmed == "***" { flush(); blocks.append(MDBlock(kind: .rule, text: "")); continue }
        if let hashes = trimmed.firstIndex(where: { $0 != "#" }), trimmed.hasPrefix("#"), trimmed[hashes] == " " {
            flush(); blocks.append(MDBlock(kind: .heading(trimmed.distance(from: trimmed.startIndex, to: hashes)), text: String(trimmed[hashes...]).trimmingCharacters(in: .whitespaces))); continue
        }
        let indent = (line.prefix(while: { $0 == " " || $0 == "\t" }).reduce(0) { $0 + ($1 == "\t" ? 4 : 1) }) / 2
        let isItem = trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") || trimmed.hasPrefix("+ ") || trimmed.range(of: #"^\d+\. "#, options: .regularExpression) != nil
        if !isItem, paragraph.isEmpty, line.first == " " || line.first == "\t", let last = blocks.last, case .bullet(let level, let marker) = last.kind {
            blocks[blocks.count - 1] = MDBlock(kind: .bullet(level, marker), text: last.text + " " + trimmed)
            continue
        }
        if trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") || trimmed.hasPrefix("+ ") {
            flush()
            var item = String(trimmed.dropFirst(2)), marker = "•"
            if item.hasPrefix("[ ] ") { marker = "☐"; item = String(item.dropFirst(4)) }
            else if item.lowercased().hasPrefix("[x] ") { marker = "☑"; item = String(item.dropFirst(4)) }
            blocks.append(MDBlock(kind: .bullet(indent, marker), text: item)); continue
        }
        if let dot = trimmed.firstIndex(of: "."), dot > trimmed.startIndex, trimmed[..<dot].allSatisfy(\.isNumber), trimmed[trimmed.index(after: dot)...].hasPrefix(" ") {
            flush(); blocks.append(MDBlock(kind: .bullet(indent, String(trimmed[...dot])), text: String(trimmed[trimmed.index(dot, offsetBy: 2)...]))); continue
        }
        if trimmed.hasPrefix(">") { flush(); blocks.append(MDBlock(kind: .quote, text: String(trimmed.drop(while: { $0 == ">" || $0 == " " })))); continue }
        paragraph.append(line)
    }
    if let c = code { blocks.append(MDBlock(kind: .code, text: c.joined(separator: "\n"))) }
    flush()
    return blocks
}

/// A note's text split into blocks once, with each block's styled text made the first time it
/// scrolls into view and kept: redrawing the page no longer parses the note again.
final class MarkdownDoc {
    let blocks: [MDBlock]
    private var styled: [Int: AttributedString] = [:]
    init(_ text: String) { blocks = markdownBlocks(text) }
    func text(_ i: Int) -> AttributedString {
        if let done = styled[i] { return done }
        let made = inline(blocks[i].text)
        styled[i] = made
        return made
    }
}

/// A meeting to copy or share: its title, summary and minutes, never the transcript under them.
func meetingText(_ note: [String: Any]) -> String {
    let lines = str(note, "body", "").components(separatedBy: "\n")
    let end = lines.firstIndex { ["## Transkript", "## Transcript"].contains($0.trimmingCharacters(in: .whitespaces)) } ?? lines.count
    return lines[..<end].joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
}

/// Most notes repeat their title as the first heading; the header already shows it.
func bodyWithoutTitle(_ note: [String: Any]) -> String {
    let body = str(note, "body", "")
    let lines = body.components(separatedBy: "\n")
    guard let first = lines.firstIndex(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }),
          lines[first].trimmingCharacters(in: .whitespaces) == "# " + str(note, "title") else { return body }
    return lines[(first + 1)...].joined(separator: "\n")
}

struct MarkdownText: View {
    let doc: MarkdownDoc
    init(_ text: String) { doc = MarkdownDoc(text) }
    init(doc: MarkdownDoc) { self.doc = doc }
    var body: some View {
        LazyVStack(alignment: .leading, spacing: 8) {
            ForEach(doc.blocks.indices, id: \.self) { i in block(i) }
        }.textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
    }
    @ViewBuilder func block(_ i: Int) -> some View {
        let b = doc.blocks[i]
        switch b.kind {
        case .heading(let level):
            Text(doc.text(i)).font(level == 1 ? .title2.bold() : level == 2 ? .title3.bold() : .headline).padding(.top, level <= 2 ? 10 : 4)
        case .paragraph:
            Text(doc.text(i)).fixedSize(horizontal: false, vertical: true)
        case .bullet(let indent, let marker):
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(marker).foregroundStyle(.secondary)
                Text(doc.text(i)).fixedSize(horizontal: false, vertical: true)
            }.padding(.leading, CGFloat(indent) * 16)
        case .quote:
            Text(doc.text(i)).italic().foregroundStyle(.secondary).padding(.leading, 12)
                .overlay(alignment: .leading) { Rectangle().fill(Color.secondary.opacity(0.4)).frame(width: 3) }
        case .code:
            ScrollView(.horizontal, showsIndicators: false) {
                Text(b.text).font(.system(.callout, design: .monospaced)).padding(10)
            }.frame(minWidth: 0, idealWidth: 0, maxWidth: .infinity, alignment: .leading)
            .background(Color.secondary.opacity(0.08)).clipShape(RoundedRectangle(cornerRadius: 6))
        case .rule:
            Divider()
        }
    }
}

// MARK: - Shared pieces

/// Lays its children out left to right and moves to a new line when the width runs out,
/// so buttons, chips and badges are never cut off with “…” in a narrow window.
struct FlowLayout: Layout {
    var spacing: CGFloat = 8
    var lineSpacing: CGFloat = 8
    private func size(_ view: LayoutSubview, _ maxWidth: CGFloat) -> CGSize {
        let ideal = view.sizeThatFits(.unspecified)
        return ideal.width <= maxWidth ? ideal : view.sizeThatFits(ProposedViewSize(width: maxWidth, height: nil))
    }
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        // Asked for an ideal size (no width offered), report the widest single child: a whole
        // row laid out in one line would make split views open wider than the window.
        let maxWidth = proposal.width ?? subviews.map { $0.sizeThatFits(.unspecified).width }.max() ?? 0
        var x: CGFloat = 0, y: CGFloat = 0, line: CGFloat = 0, widest: CGFloat = 0
        for view in subviews {
            let s = size(view, maxWidth)
            if x > 0 && x + s.width > maxWidth { y += line + lineSpacing; x = 0; line = 0 }
            x += s.width + spacing; line = max(line, s.height); widest = max(widest, x - spacing)
        }
        return CGSize(width: min(widest, maxWidth), height: y + line)
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX, y = bounds.minY, line: CGFloat = 0
        for view in subviews {
            let s = size(view, bounds.width)
            if x > bounds.minX && x + s.width > bounds.maxX { y += line + lineSpacing; x = bounds.minX; line = 0 }
            view.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(s))
            x += s.width + spacing; line = max(line, s.height)
        }
    }
}

struct Heading: View {
    let title: String; let subtitle: String
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.largeTitle.bold())
            Text(subtitle).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }.padding(.bottom, 14)
    }
}

struct Badge: View {
    let text: String; var color: Color = .secondary
    var body: some View {
        Text(text).font(.caption.weight(.medium)).padding(.horizontal, 7).padding(.vertical, 2)
            .foregroundStyle(color).background(color.opacity(0.12)).clipShape(Capsule())
    }
}

struct Tile: View {
    let title: String; let value: String; let detail: String
    var action: (() -> Void)? = nil
    var body: some View {
        let content = GroupBox {
            VStack(alignment: .leading, spacing: 8) {
                Text(title).foregroundStyle(.secondary)
                Text(value).font(.title2.weight(.semibold)).lineLimit(1).minimumScaleFactor(0.6)
                HStack(alignment: .bottom) {
                    Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(2).fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 4)
                    if action != nil { Image(systemName: "arrow.right.circle").foregroundStyle(Color.accentColor) }
                }
            }.padding(8).frame(maxWidth: .infinity, minHeight: 92, maxHeight: 92, alignment: .topLeading)
        }
        if let action { Button(action: action) { content }.buttonStyle(.plain).help(L("Show in Vault")) } else { content }
    }
}

// MARK: - Plain-language pieces for first-time users

/// Inline two-language text for the explanatory copy (short labels go through L()).
func T(_ en: String, _ tr: String) -> String { Lang.code == "tr" ? tr : en }
/// The version `carry app install` writes into Info.plist, without a local build's commit (0.12.0+abc1234).
let appVersion = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String)?.split(separator: "+").first.map(String.init)
/// The day the app was built: `carry app install` compiles it at install time.
let appBuilt = Bundle.main.executablePath.flatMap { (try? FileManager.default.attributesOfItem(atPath: $0))?[.modificationDate] as? Date }
/// "Version 0.12.0 · Oct 15" under PILOT · LOCAL, so a window still running an older build shows it.
var versionLabel: String? {
    guard let version = appVersion else { return nil }
    let out = DateFormatter(); out.locale = Lang.locale; out.setLocalizedDateFormatFromTemplate("d MMM")
    return T("Version ", "Sürüm ") + version + (appBuilt.map { " · " + out.string(from: $0) } ?? "")
}

func pageName(_ key: String) -> String {
    switch key {
    case "Overview": return T("Today", "Bugün")
    case "Projects": return T("Projects", "Projeler")
    case "Tasks": return T("Tasks", "Görevler")
    case "Vault": return T("Notes", "Notlar")
    case "Graph": return T("Map", "Harita")
    case "Search": return T("Search notes", "Notlarda ara")
    case "Review": return T("Review", "İncele")
    case "Meetings": return T("Meetings", "Toplantılar")
    case "Proposals": return T("Change proposals", "Değişiklik önerileri")
    default: return T("Settings", "Ayarlar")
    }
}
func tabName(_ key: String) -> String {
    switch key {
    case "Search": return T("Search and index", "Arama ve indeks")
    case "Sources": return T("Note folders", "Not klasörleri")
    case "Trello": return "Trello"
    case "Harvest": return T("Session recap", "Oturum özeti")
    case "Clients": return T("Assistants", "Asistanlar")
    default: return T("General", "Genel")
    }
}

/// A short, friendly explanation at the top of a page: what it is and what to do here.
struct PageIntro: View {
    let icon: String; let title: String; let text: String
    var body: some View {
        HStack(alignment: .top, spacing: 14) {
            Image(systemName: icon).font(.system(size: 26)).foregroundStyle(Color.accentColor).frame(width: 36)
            VStack(alignment: .leading, spacing: 6) {
                Text(title).font(.largeTitle.bold())
                Text(text).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }.padding(.bottom, 10)
    }
}

/// ⓘ next to a term: explains it in a popover.
struct InfoButton: View {
    let text: String
    @State private var shown = false
    var body: some View {
        Button { shown.toggle() } label: { Image(systemName: "questionmark.circle") }
            .buttonStyle(.borderless).foregroundStyle(.secondary)
            .popover(isPresented: $shown, arrowEdge: .bottom) {
                Text(text).padding(14).frame(width: 300, alignment: .leading).fixedSize(horizontal: false, vertical: true)
            }
    }
}

let glossary: [(String, String, String, String)] = [
    ("Knowledge base", "Bilgi bankası",
     "The notes your assistant searches through Carry: your own notes folder, your team's notes from GitHub, or both. Carry keeps them searchable and only reads them unless you allow otherwise.",
     "Asistanınızın Carry üzerinden aradığı notlar: kendi not klasörünüz, ekibinizin GitHub'daki notları ya da ikisi. Carry onları aranabilir tutar; siz izin vermedikçe yalnızca okur."),
    ("Notes folder", "Not klasörü",
     "The folder where your notes live as plain text files (Markdown, .md). Apps like Obsidian call it a vault. Carry only reads it unless you allow otherwise.",
     "Notlarınızın düz metin dosyaları (Markdown, .md) olarak durduğu klasör. Obsidian gibi uygulamalar buna \u{201C}vault\u{201D} (kasa) der. Siz izin vermedikçe Carry yalnızca okur."),
    ("Assistant", "Asistan",
     "An AI tool such as Claude Code or Codex. Once connected, it searches your knowledge base through Carry before answering and shows the notes it used.",
     "Claude Code veya Codex gibi bir yapay zekâ aracı. Bağlandığında, cevap vermeden önce Carry üzerinden bilgi bankanızda arar ve kullandığı notları gösterir."),
    ("Search data", "Arama için hazırlanan bilgiler",
     "What Carry prepares from your notes so it can find the right one quickly. It updates by itself when notes change and can always be rebuilt.",
     "Carry'nin doğru notu hızlıca bulmak için notlarınızdan hazırladığı bilgiler. Notlar değişince kendiliğinden güncellenir ve her zaman yeniden oluşturulabilir."),
    ("Chat notes", "Sohbet notları",
     "When a chat with your assistant ends, Carry picks out decisions, facts and unfinished work and saves them as drafts for you.",
     "Asistanınızla bir sohbet bittiğinde Carry kararları, bilgileri ve yarım kalan işleri seçip sizin için taslak olarak kaydeder."),
    ("Meetings", "Toplantılar",
     "Carry records a meeting on this Mac and writes down what is said, from your microphone and the sound of the call. When it ends the transcript is saved with your notes; Whisper then transcribes the audio again on this Mac and the audio is deleted. Your connected assistant summarises the meeting once; with none connected the transcript stays as it is. Its decisions, open items and facts wait for you on the Review page.",
     "Carry toplantıyı bu Mac'te kaydeder ve konuşulanı yazıya döker: mikrofonunuzdan ve görüşmenin sesinden. Toplantı bitince transkript notlarınıza kaydedilir; ardından Whisper sesi bu Mac'te yeniden yazıya döker ve ses silinir. Bağlı asistanınız toplantıyı bir kez özetler; bağlı asistan yoksa transkript olduğu gibi kalır. Kararlar, açık işler ve bilgiler İncele sayfasında sizi bekler."),
    ("Inbox", "Gelen kutusu",
     "The + folder, where new session recaps and captures collect. What waits for you there is on the Review page.",
     "Yeni oturum özetlerinin ve kayıtların toplandığı + klasörü. Orada sizi bekleyenler İncele sayfasındadır."),
    ("Draft", "Taslak",
     "A note you have not checked yet. Session recaps in your Inbox wait for you on the Review page. Notes your assistants write elsewhere are marked as drafts too, but they are searchable and never wait for you; approve one when you have checked it.",
     "Henüz kontrol etmediğiniz not. Gelen kutusundaki oturum özetleri İncele sayfasında sizi bekler. Asistanlarınızın başka yerlere yazdığı notlar da taslak işaretlidir ama aranabilir ve sizi beklemez; kontrol ettiğinizde onaylayabilirsiniz."),
    ("Change proposals", "Değişiklik önerileri",
     "Corrections an assistant proposes to notes it may not change directly. You accept or reject each one.",
     "Asistanın doğrudan değiştiremediği notlar için önerdiği düzeltmeler. Her birini siz kabul eder ya da reddedersiniz."),
]

struct GuideSheet: View {
    @ObservedObject var model: Model
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack { Text(T("How Carry works", "Carry nasıl çalışır?")).font(.title.bold()); Spacer(); Button(T("Close", "Kapat")) { dismiss() }.keyboardShortcut(.cancelAction) }.padding(24)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    Text(T("Carry connects your AI assistant to your knowledge base: your own notes, your team's, or both. When you ask Claude Code or Codex something, it searches the knowledge base through Carry before answering and shows which note each part of the answer came from. Your notes stay on this Mac, where they are. Carry can also create a new notes folder, and when a chat or a meeting ends it saves what was decided as drafts for you to check.",
                           "Carry, yapay zekâ asistanınızı bilgi bankanıza bağlar: kendi notlarınıza, ekibinizin notlarına ya da ikisine. Claude Code veya Codex'e bir şey sorduğunuzda cevap vermeden önce Carry üzerinden bilgi bankasında arar ve cevabın her kısmının hangi nottan geldiğini gösterir. Notlarınız bu Mac'te, oldukları yerde kalır. Carry isterseniz yeni bir not klasörü de oluşturur; bir sohbet ya da toplantı bitince alınan kararları kontrol etmeniz için taslak olarak kaydeder."))
                        .fixedSize(horizontal: false, vertical: true)
                    FlowLayout {
                        Button(T("Use it with my assistant", "Asistanımla kullan")) { dismiss(); model.page = "Settings"; model.settingsTab = "Clients" }
                        Button(T("Write my first note", "İlk notumu yaz")) { dismiss(); model.showNewNote = true }
                        Button(T("Review session recaps", "Oturum özetlerini incele")) { dismiss(); model.page = "Review" }
                        Button(T("Record a meeting", "Toplantı kaydet")) { dismiss(); model.page = "Meetings" }
                    }
                    Divider()
                    ForEach(glossary.indices, id: \.self) { i in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(T(glossary[i].0, glossary[i].1)).font(.headline)
                            Text(T(glossary[i].2, glossary[i].3)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    Button(T("Run the setup guide again", "Kurulum rehberini yeniden aç")) { dismiss(); model.startOnboarding() }
                }.padding(24)
            }
        }.frame(width: 560, height: 620)
    }
}

/// Opens Terminal in the notes folder and starts the assistant there (macOS asks once to allow it).
@MainActor func launchAssistant(_ client: String, in root: String) -> String? {
    let quoted = "'" + root.replacingOccurrences(of: "'", with: "'\\''") + "'"
    let command = "cd \(quoted) && \(client)"
    let escaped = command.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
    var error: NSDictionary?
    NSAppleScript(source: "tell application \"Terminal\"\nactivate\ndo script \"\(escaped)\"\nend tell")?.executeAndReturnError(&error)
    return error == nil ? nil : T("Terminal could not be opened. Allow Carry to control Terminal in System Settings › Privacy & Security › Automation.",
                                  "Terminal açılamadı. Sistem Ayarları › Gizlilik ve Güvenlik › Otomasyon bölümünden Carry'nin Terminal'i kontrol etmesine izin verin.")
}

/// Write a first note without leaving Carry.
struct NewNoteSheet: View {
    @ObservedObject var model: Model
    @Environment(\.dismiss) private var dismiss
    @State private var title = ""
    @State private var text = ""
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(T("New note", "Yeni not")).font(.title2.bold())
            Text(T("Write anything your assistant should know: a project, a decision, how you like things done. You can edit it later in any text app.",
                   "Asistanınızın bilmesini istediğiniz her şeyi yazın: bir proje, bir karar, işlerin nasıl yapılmasını sevdiğiniz. Daha sonra herhangi bir metin uygulamasında düzenleyebilirsiniz."))
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            TextField(T("Title, e.g. Website redesign", "Başlık, örn. Web sitesi yenileme"), text: $title).textFieldStyle(.roundedBorder)
            TextEditor(text: $text).font(.body).frame(minHeight: 180).overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.secondary.opacity(0.3)))
            HStack {
                Spacer()
                Button(T("Cancel", "Vazgeç")) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(T("Save note", "Notu kaydet")) {
                    model.run("note_create", ["title": title, "body": text]) { value in
                        dismiss(); model.refresh(); model.openNote(str(value, "path"))
                        model.notice = T("Note saved. Carry adds it to search in a few seconds.", "Not kaydedildi. Carry birkaç saniye içinde aramaya ekler.")
                    }
                }.buttonStyle(.borderedProminent).disabled(title.trimmingCharacters(in: .whitespaces).isEmpty).keyboardShortcut(.defaultAction)
            }
        }.padding(24).frame(width: 560)
    }
}

// MARK: - First run

struct Onboarding: View {
    @ObservedObject var model: Model
    @State private var notesLanguage = Lang.code == "tr" ? "Turkish" : "English"
    let steps = [("Welcome", "Tanışma"), ("Knowledge base", "Bilgi bankası"), ("Assistant", "Asistan"), ("Ready", "Hazır")]
    /// Opened again from Settings: there is a setup to go back to, so the guide can be closed.
    var hasSetup: Bool { !model.snapshot.isEmpty && !model.sources.isEmpty }
    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 18) {
                HStack(spacing: 8) {
                    Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 30, height: 30)
                    Text("Carry").font(.title2.bold())
                }
                Spacer()
                ForEach(steps.indices, id: \.self) { i in
                    HStack(spacing: 6) {
                        Image(systemName: i < model.onboardingStep ? "checkmark.circle.fill" : (i == model.onboardingStep ? "circle.inset.filled" : "circle"))
                            .foregroundStyle(i <= model.onboardingStep ? Color.accentColor : Color.secondary)
                        Text(T(steps[i].0, steps[i].1)).font(.callout).foregroundStyle(i == model.onboardingStep ? .primary : .secondary)
                    }
                }
                Spacer()
                Picker("", selection: $model.language) { Text("Türkçe").tag("tr"); Text("English").tag("en") }.pickerStyle(.segmented).labelsHidden().frame(width: 150)
                if hasSetup { Button(T("Close the guide", "Rehberi kapat")) { model.onboarding = false }.keyboardShortcut(.cancelAction) }
            }.padding(20)
            Divider()
            if !model.error.isEmpty {
                HStack { Text(model.error).textSelection(.enabled); Spacer(); Button { model.error = "" } label: { Image(systemName: "xmark") }.buttonStyle(.plain) }
                    .padding(12).foregroundStyle(.red).background(Color.red.opacity(0.07))
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    switch model.onboardingStep {
                    case 0: welcome
                    case 1: notes
                    case 2: assistant
                    default: ready
                    }
                }.padding(40).frame(maxWidth: 780, alignment: .leading).frame(maxWidth: .infinity)
            }
            if model.busy { HStack { ProgressView().controlSize(.small); Text(T("Working…", "Hazırlanıyor…")) }.padding(10) }
        }.disabled(model.busy)
    }

    func point(_ icon: String, _ title: String, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 14) {
            Image(systemName: icon).font(.title2).foregroundStyle(Color.accentColor).frame(width: 34)
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.headline)
                Text(text).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    var welcome: some View {
        VStack(alignment: .leading, spacing: 22) {
            Text(T("Welcome to Carry", "Carry'ye hoş geldiniz")).font(.largeTitle.bold())
            Text(T("Carry connects your AI assistant to your knowledge base.",
                   "Carry, yapay zekâ asistanınızı bilgi bankanıza bağlar.")).font(.title3).foregroundStyle(.secondary)
            Text(T("Carry works with Claude Code and Codex on this Mac.",
                   "Carry bu Mac'te Claude Code ve Codex ile çalışır."))
                .padding(10).background(Color.accentColor.opacity(0.08)).clipShape(RoundedRectangle(cornerRadius: 8)).fixedSize(horizontal: false, vertical: true)
            point("brain.head.profile", T("Your assistant searches your knowledge base", "Asistanınız bilgi bankanızda arar"),
                  T("When you ask a question, your connected assistant looks up the related parts of your notes, or your team's, through Carry before it answers.",
                    "Bir soru sorduğunuzda bağlı asistanınız, cevap vermeden önce Carry üzerinden notlarınızın ya da ekibinizin notlarının ilgili bölümlerine bakar."))
            point("quote.bubble", T("You see where answers come from", "Cevabın nereden geldiğini görürsünüz"),
                  T("Each search shows in the chat, and the answer names the notes it used, so you can tell what came from your knowledge base.",
                    "Her arama sohbette görünür ve cevap kullandığı notları gösterir; böylece neyin bilgi bankanızdan geldiğini bilirsiniz."))
            point("text.bubble", T("Optional: chats turn into notes", "İsteğe bağlı: sohbetlerden not çıkar"),
                  T("When chat notes are on, Carry saves the decisions and to-dos from your chats as drafts for you to check.",
                    "Sohbet notları açıkken Carry, sohbetlerinizdeki kararları ve yapılacak işleri kontrol etmeniz için taslak olarak kaydeder."))
            point("lock.shield", T("Your files stay on your Mac", "Dosyalarınız Mac'inizde kalır"),
                  T("Your notes are ordinary text files in a folder you choose. Only the parts related to a question go to the assistant you use; some search options also use an online service, and they say so.",
                    "Notlarınız seçtiğiniz bir klasörde duran sıradan metin dosyalarıdır. Yalnızca sorunuzla ilgili bölümler kullandığınız asistana gider; bazı arama seçenekleri ayrıca çevrimiçi bir hizmet kullanır ve bunu açıkça belirtir."))
            HStack {
                Button(T("Let's start", "Başlayalım")) { model.prepareWorkspace { model.onboardingStep = 1 } }.buttonStyle(.borderedProminent).controlSize(.large).keyboardShortcut(.defaultAction)
                Spacer()
                if !hasSetup { Button(T("Choose my existing Carry setup…", "Mevcut Carry kurulumumu seç…")) { model.chooseWorkspace(create: false) }.buttonStyle(.link) }
            }.padding(.top, 8)
        }
    }

    var notes: some View {
        VStack(alignment: .leading, spacing: 20) {
            Text(T("Connect your knowledge base", "Bilgi bankanızı bağlayın")).font(.largeTitle.bold())
            Text(T("Choose the folder of notes your assistant should search. No notes yet? Carry can create a new folder for you.",
                   "Asistanınızın arayacağı not klasörünü seçin. Henüz notunuz yok mu? Carry sizin için yeni bir klasör oluşturabilir.")).foregroundStyle(.secondary)
            if let first = model.localSources.first {
                GroupBox {
                    HStack {
                        Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                        VStack(alignment: .leading) { Text(T("A notes folder is already connected", "Bağlı bir not klasörünüz zaten var")).font(.headline); Text(str(first, "root")).font(.caption).foregroundStyle(.secondary) }
                        Spacer()
                        Button(T("Continue with it", "Bununla devam et")) { model.onboardingStep = 2 }.buttonStyle(.borderedProminent)
                    }.padding(8)
                }
            }
            HStack(alignment: .top, spacing: 18) {
                GroupBox {
                    VStack(alignment: .leading, spacing: 12) {
                        Image(systemName: "folder.badge.person.crop").font(.largeTitle).foregroundStyle(Color.accentColor)
                        Text(T("I have .md note files", "Bilgisayarımda .md not dosyalarım var")).font(.title3.bold())
                        Text(T("Choose the folder with notes whose file names end in .md (for example an Obsidian folder). Apple Notes, Word and PDF files are not added this way. Your notes' contents are not changed.",
                               "Dosya adı .md ile biten notların bulunduğu klasörü seçin (örneğin bir Obsidian klasörü). Apple Notlar, Word ve PDF dosyaları bu yolla eklenmez. Notlarınızın içeriği değiştirilmez."))
                            .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 0)
                        Button(T("Choose my notes folder…", "Not klasörümü seç…")) { useExisting() }.buttonStyle(.borderedProminent)
                    }.padding(12).frame(maxWidth: .infinity, minHeight: 280, alignment: .topLeading)
                }
                GroupBox {
                    VStack(alignment: .leading, spacing: 12) {
                        Image(systemName: "sparkles.rectangle.stack").font(.largeTitle).foregroundStyle(Color.accentColor)
                        Text(T("Create a new notes folder", "Yeni bir not klasörü oluştur")).font(.title3.bold())
                        Text(T("Carry prepares a folder for your notes, with a short guide for your assistant and tidy sub-folders. You write your first note right after.",
                               "Carry notlarınız için bir klasör hazırlar: içinde asistanınız için kısa bir kılavuz ve düzenli alt klasörler olur. Hemen ardından ilk notunuzu yazabilirsiniz."))
                            .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        Picker(T("Language of chat notes", "Sohbet notlarının dili"), selection: $notesLanguage) { Text("Türkçe").tag("Turkish"); Text("English").tag("English") }.pickerStyle(.segmented)
                        Text(T("Location: ", "Konum: ") + suggestedFolder).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                        FlowLayout {
                            Button(T("Create my notes folder", "Not klasörümü oluştur")) { createNotes(at: suggestedFolder) }.buttonStyle(.borderedProminent)
                            Button(T("Create somewhere else…", "Başka konumda oluştur…")) { if let f = folder(T("Choose or create an empty folder for your notes", "Notlarınız için boş bir klasör seçin ya da oluşturun")) { createNotes(at: f) } }
                        }
                    }.padding(12).frame(maxWidth: .infinity, minHeight: 280, alignment: .topLeading)
                }
            }
            Button(T("Back", "Geri")) { model.onboardingStep = 0 }.buttonStyle(.link)
        }
    }

    var suggestedFolder: String {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let base = T("Carry Notes", "Carry Notları")
        var candidate = docs.appendingPathComponent(base)
        var n = 2
        while let items = try? FileManager.default.contentsOfDirectory(atPath: candidate.path), !items.filter({ !$0.hasPrefix(".") }).isEmpty {
            candidate = docs.appendingPathComponent("\(base) \(n)"); n += 1
        }
        return candidate.path
    }

    func createNotes(at target: String) {
        try? FileManager.default.createDirectory(atPath: target, withIntermediateDirectories: true)
        model.run("vault_preview", ["target": target, "language": notesLanguage, "capture": false]) { plan in
            model.run("vault_apply", ["id": str(plan, "id")]) { _ in
                model.vaultSource = ""; model.refresh(); model.onboardingStep = 2
            }
        }
    }

    func useExisting() {
        guard let root = folder(T("Choose the folder that holds your notes", "Notlarınızın durduğu klasörü seçin")) else { return }
        // Check before connecting: a folder without .md files would leave the user with an empty app.
        var count = 0
        if let walker = FileManager.default.enumerator(atPath: root) {
            while let item = walker.nextObject() as? String { if item.lowercased().hasSuffix(".md") { count += 1; if count > 2000 { break } } }
        }
        if count == 0 {
            model.error = T("No .md note files were found in that folder. Choose another folder, or create a new notes folder on the right.",
                            "Bu klasörde .md not dosyası bulunamadı. Başka bir klasör seçin ya da sağdan yeni bir not klasörü oluşturun.")
            return
        }
        model.notice = T("\(count) note file(s) found.", "\(count) not dosyası bulundu.")
        let taken = Set(model.sources.map { str($0, "source_id") })
        var sid = "notes", n = 2
        while taken.contains(sid) { sid = "notes-\(n)"; n += 1 }
        model.run("add_source", ["source_id": sid, "root": root, "writable": false]) { _ in
            model.vaultSource = ""; model.refresh(); model.onboardingStep = 2
        }
    }

    var assistant: some View {
        VStack(alignment: .leading, spacing: 20) {
            Text(T("Connect your assistant", "Asistanınızı bağlayın")).font(.largeTitle.bold())
            Text(T("An assistant is an AI tool you talk to, such as Claude Code or Codex. Connecting one is enough.",
                   "Asistan, konuştuğunuz bir yapay zekâ aracıdır; Claude Code veya Codex gibi. Birini bağlamanız yeterli.")).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            AssistantCard(model: model, client: "claude")
            AssistantCard(model: model, client: "codex")
            FlowLayout {
                Button(T("Continue", "Devam")) { model.onboardingStep = 3 }.buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                if !model.anyAssistantConnected { Button(T("Skip for now", "Şimdilik atla")) { model.onboardingStep = 3 } }
                Button(T("Back", "Geri")) { model.onboardingStep = 1 }.buttonStyle(.link)
            }
        }.onAppear { model.loadAssistants() }
    }

    var ready: some View {
        let root = model.notesRoot
        let connected = ["claude", "codex"].filter { (model.assistants[$0] as? [String: Any])?["connected"] as? Bool == true }
        return VStack(alignment: .leading, spacing: 20) {
            Text(connected.isEmpty ? T("Your notes are connected", "Notlarınız bağlandı") : T("You're all set", "Hazırsınız")).font(.largeTitle.bold())
            if connected.isEmpty {
                Text(T("No assistant is connected yet, so nothing can search your notes for now. You can connect one any time under Settings › Assistants.",
                       "Henüz bir asistan bağlı değil; şimdilik notlarınızda arama yapan bir şey yok. İstediğiniz zaman Ayarlar › Asistanlar'dan bağlayabilirsiniz."))
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Button(T("Connect an assistant", "Asistan bağla")) { model.onboardingStep = 2 }
            } else {
                Text(T("Here is how you use Carry day to day:", "Carry'yi günlük olarak şöyle kullanırsınız:")).foregroundStyle(.secondary)
            }
            if model.ownNotes == 0 {
                point("square.and.pencil", T("Write your first note", "İlk notunuzu yazın"),
                      T("Your assistant can only use what is written down. Start with something it should know: a project, a decision, a preference.",
                        "Asistanınız yalnızca yazılı olanı kullanabilir. Bilmesini istediğiniz bir şeyle başlayın: bir proje, bir karar, bir tercih."))
                Button(T("Write my first note", "İlk notumu yaz")) { model.showNewNote = true }.buttonStyle(.borderedProminent).padding(.leading, 48)
            }
            if !connected.isEmpty {
                point("play.circle.fill", T("Start your assistant with your notes", "Asistanınızı notlarınızla başlatın"),
                      T("Carry opens Terminal in your notes folder and starts it. The first time, it may ask permission to use Carry: allow it.",
                        "Carry, Terminal'i not klasörünüzde açıp asistanı başlatır. İlk seferde Carry'yi kullanmak için izin isteyebilir: izin verin."))
                FlowLayout {
                    ForEach(connected, id: \.self) { client in
                        let name = client == "claude" ? "Claude Code" : "Codex"
                        Button(T("Start \(name)", "\(name)'u başlat")) { if let e = launchAssistant(client, in: root) { model.error = e } }.buttonStyle(.borderedProminent)
                    }
                }.padding(.leading, 48)
                DisclosureGroup(T("Prefer to type it yourself?", "Kendiniz yazmak ister misiniz?")) {
                    Text("cd \"\(root)\" && \(connected[0])").font(.system(.callout, design: .monospaced)).textSelection(.enabled).padding(8).background(Color.secondary.opacity(0.1)).clipShape(RoundedRectangle(cornerRadius: 6))
                }.padding(.leading, 48)
                point("text.bubble", T("Ask as you normally would", "Her zamanki gibi sorun"),
                      T("Your assistant looks up the related parts of your notes before it answers and shows which notes it used.",
                        "Asistanınız cevap vermeden önce notlarınızın ilgili bölümlerine bakar ve hangi notları kullandığını gösterir."))
                point("tray", T("Check the drafts now and then", "Taslaklara arada bir göz atın"),
                      T("After chats, Carry puts what is worth keeping into your Inbox. Go through it on the Review page and approve what is right.",
                        "Sohbetlerden sonra Carry saklanmaya değer olanları Gelen kutunuza koyar. İncele sayfasında gözden geçirip doğru olanları onaylayın."))
            }
            FlowLayout {
                Button(T("Open the home page", "Ana sayfayı aç")) { model.finishOnboarding() }.controlSize(.large).keyboardShortcut(.defaultAction)
                if !root.isEmpty { Button(T("Show notes folder in Finder", "Not klasörünü Finder'da göster")) { NSWorkspace.shared.open(URL(fileURLWithPath: root)) } }
            }.padding(.top, 6)
        }
    }
}

/// One assistant: installed? connected to the notes folder? One button to connect it.
struct AssistantCard: View {
    @ObservedObject var model: Model
    let client: String
    @State private var preview: [String: Any] = [:]
    var name: String { client == "claude" ? "Claude Code" : "Codex" }
    var info: [String: Any] { model.assistants[client] as? [String: Any] ?? [:] }
    var installURL: URL { URL(string: client == "claude" ? "https://docs.anthropic.com/en/docs/claude-code/overview" : "https://github.com/openai/codex")! }
    var body: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Image(systemName: client == "claude" ? "sparkle" : "terminal").font(.title3).foregroundStyle(Color.accentColor).frame(width: 26)
                    Text(name).font(.headline)
                    Spacer()
                    if info["connected"] as? Bool == true { Badge(text: T("Set up", "Bağlantı ayarlandı"), color: .green) }
                    else if info["installed"] as? Bool == false { Badge(text: T("Not installed", "Kurulu değil")) }
                    else if !info.isEmpty { Badge(text: T("Not connected", "Bağlı değil"), color: .orange) }
                }
                if info["connected"] as? Bool == true {
                    Text(T("\(name) can search your notes. The first time you start it here, it may ask permission to use Carry: allow it.",
                           "\(name) notlarınızda arama yapabilir. Buradan ilk başlattığınızda Carry'yi kullanmak için izin isteyebilir: izin verin.")).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    Button(T("Start \(name) with my notes", "\(name)'u notlarımla başlat")) { if let e = launchAssistant(client, in: model.notesRoot) { model.error = e } }.disabled(model.notesRoot.isEmpty)
                } else if info["installed"] as? Bool == false {
                    Text(T("\(name) was not found on this Mac.", "\(name) bu Mac'te bulunamadı.")).foregroundStyle(.secondary)
                    FlowLayout {
                        Link(T("Open install steps", "Kurulum adımlarını aç"), destination: installURL)
                        Button(T("Check again", "Yeniden kontrol et")) { model.loadAssistants() }.buttonStyle(.link)
                    }
                } else if preview.isEmpty {
                    Text(T("Lets \(name) search your notes. Carry adds one small settings file to your notes folder; you can undo it any time.",
                           "\(name)'in notlarınızda arama yapmasını sağlar. Carry, not klasörünüze küçük bir ayar dosyası ekler; istediğiniz zaman geri alabilirsiniz.")).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    Button(T("Connect \(name)", "\(name)'i bağla")) {
                        model.run("connection_preview", ["client": client, "project": model.notesRoot, "source_id": "", "prompts": false, "proposals": false, "executable": ""]) { preview = $0 }
                    }.buttonStyle(.borderedProminent).disabled(model.notesRoot.isEmpty)
                } else {
                    Text(T("Carry will set up the connection in this folder. Your notes will not change.", "Carry bu klasörde asistan bağlantısını ayarlayacak. Notlarınız değişmeyecek.")).fontWeight(.medium)
                    DisclosureGroup(T("Technical details", "Teknik ayrıntılar")) {
                        Text(str(preview, "summary", "")).font(.system(.caption, design: .monospaced)).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                    }
                    FlowLayout {
                        Button(T("Connect", "Bağla")) {
                            model.run("connection_apply", ["id": str(preview, "id")]) { _ in
                                preview = [:]; model.loadAssistants(); model.refresh()
                                model.notice = T("\(name) is connected. Open it in your notes folder; the first time it asks you to approve Carry.", "\(name) bağlandı. Not klasörünüzde açın; ilk seferde Carry'yi onaylamanızı ister.")
                            }
                        }.buttonStyle(.borderedProminent)
                        Button(T("Cancel", "Vazgeç")) { preview = [:] }
                    }
                }
            }.padding(10).frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

// MARK: - Home: setup status in plain words

struct SetupChecklist: View {
    @ObservedObject var model: Model
    var index: [String: Any] { model.snapshot["index"] as? [String: Any] ?? [:] }
    var schedule: [String: Any] { model.vault["schedule"] as? [String: Any] ?? [:] }
    var assistantConnected: Bool { ["claude", "codex"].contains { (model.assistants[$0] as? [String: Any])?["connected"] as? Bool == true } }
    var searchReady: Bool { str(index, "state") == "fresh" }
    var body: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 10) {
                    Image(systemName: searchReady && assistantConnected ? "checkmark.seal.fill" : "exclamationmark.circle.fill")
                        .font(.title2).foregroundStyle(searchReady && assistantConnected ? .green : .orange)
                    Text(!(searchReady && assistantConnected) ? T("Almost there. Finish the steps marked below.", "Neredeyse hazır. Aşağıda işaretli adımları tamamlayın.")
                         : model.ownNotes == 0 ? T("Setup is complete. Start by adding your first note.", "Kurulum tamamlandı. İlk notunuzu ekleyerek başlayın.")
                         : T("All set. Your assistant can search your \(str(index, "indexed_files", "0")) notes.", "Her şey hazır. Asistanınız \(str(index, "indexed_files", "0")) notunuzda arama yapabiliyor.")).font(.headline)
                }
                Divider()
                row(!model.localSources.isEmpty, T("Notes folder", "Not klasörü"),
                    model.localSources.isEmpty ? T("None yet", "Henüz yok") : str(model.vault, "root", str(model.localSources.first ?? [:], "root")),
                    action: model.localSources.isEmpty ? (T("Add", "Ekle"), { model.startOnboarding() }) : nil)
                row(searchReady, T("Search", "Arama"),
                    searchReady ? (str(index, "indexed_files", "0") == "0" ? T("Ready (no notes to search yet)", "Hazır (henüz aranacak not yok)") : T("Ready", "Hazır")) : (str(index, "state") == "unavailable" ? T("Not built yet", "Henüz hazır değil") : T("Updating after recent changes…", "Son değişikliklerden sonra güncelleniyor…")),
                    action: str(index, "state") == "unavailable" ? (T("Build now", "Şimdi hazırla"), { model.run("index") { model.job = $0 } }) : nil,
                    pending: !searchReady && str(index, "state") != "unavailable")
                ForEach(["claude", "codex"], id: \.self) { client in
                    let info = model.assistants[client] as? [String: Any] ?? [:]
                    let name = client == "claude" ? "Claude Code" : "Codex"
                    if info["installed"] as? Bool == true || info["connected"] as? Bool == true {
                        row(info["connected"] as? Bool == true, name,
                            info["connected"] as? Bool == true ? T("Set up", "Bağlantı ayarlandı") : T("Not connected yet", "Henüz bağlı değil"),
                            action: info["connected"] as? Bool == true ? nil : (T("Connect", "Bağla"), { model.page = "Settings"; model.settingsTab = "Clients" }))
                    }
                }
                let nightly = schedule["installed"] as? Bool == true && schedule["this_workspace"] as? Bool != false
                let chatEnd = model.assistants["chat_end"] as? Bool == true
                let time = String(format: "%02d:%02d", Int(num(schedule, "hour")), Int(num(schedule, "minute")))
                row(nightly || chatEnd, T("Chat notes", "Sohbet notları"),
                    chatEnd && nightly ? T("When a chat ends, and every evening at \(time)", "Sohbet bitince ve her akşam \(time)")
                    : chatEnd ? T("When a chat ends", "Sohbet bitince")
                    : nightly ? T("Every evening at \(time)", "Her akşam \(time)")
                    : T("Off: your chats are not turned into notes", "Kapalı: sohbetleriniz nota dönüşmüyor"),
                    action: nightly || chatEnd ? nil : (T("Turn on", "Aç"), { model.page = "Settings"; model.settingsTab = "Harvest" }), optional: true)
            }.padding(10).frame(maxWidth: .infinity, alignment: .leading)
        }
    }
    func row(_ done: Bool, _ title: String, _ detail: String, action: (String, () -> Void)? = nil, pending: Bool = false, optional: Bool = false) -> some View {
        HStack(spacing: 10) {
            Image(systemName: done ? "checkmark.circle.fill" : (pending ? "arrow.triangle.2.circlepath" : (optional ? "circle" : "exclamationmark.circle")))
                .foregroundStyle(done ? .green : (optional || pending ? .secondary : .orange)).frame(width: 18)
            Text(title).frame(width: 130, alignment: .leading)
            Text(detail).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            Spacer()
            if let action { Button(action.0, action: action.1) }
        }
    }
}

struct HowToCard: View {
    @AppStorage("hideHowTo") private var hidden = false
    var body: some View {
        if !hidden {
            GroupBox {
                VStack(alignment: .leading, spacing: 10) {
                    HStack { Label(T("How to use Carry", "Carry nasıl kullanılır?"), systemImage: "lightbulb").font(.headline); Spacer(); Button(T("Hide", "Gizle")) { hidden = true }.buttonStyle(.link) }
                    Text(T("1. Open Claude Code or Codex in your notes folder.   2. Ask as usual; it checks your notes first.   3. After chats, review the drafts Carry puts in your Inbox.",
                           "1. Claude Code veya Codex'i not klasörünüzde açın.   2. Her zamanki gibi sorun; önce notlarınıza bakar.   3. Sohbetlerden sonra Carry'nin Gelen kutusuna koyduğu taslakları gözden geçirin."))
                        .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }.padding(10).frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }
}

// MARK: - Overview

// MARK: - Review: one place to go through drafts

/// What waits for the owner: inbox drafts (chat digests, captures). The rule lives in Python
/// (vaultview.awaits_review); assistants' notes elsewhere stay drafts without queueing here.
func reviewable(_ files: [[String: Any]]) -> [[String: Any]] {
    files.filter { $0["review"] as? Bool == true }.sorted { num($0, "modified") > num($1, "modified") }
}

struct ReviewView: View {
    @ObservedObject var model: Model
    @State private var folder = ""
    @State private var picked: Set<String> = []
    @State private var confirmAll = false
    /// What the owner passed as unsure, in every recap, to settle once they know.
    @State private var unsure: [[String: Any]] = []
    @State private var showUnsure = false
    func top(_ f: [String: Any]) -> String { str(f, "path").contains("/") ? String(str(f, "path").split(separator: "/")[0]) : "" }
    var all: [[String: Any]] { model.reviewFiles }
    var drafts: [[String: Any]] { folder.isEmpty ? all : all.filter { top($0) == folder } }
    /// What bulk approval may touch: chat digests are decided item by item, never approved wholesale.
    var bulk: [[String: Any]] { drafts.filter { $0["approvable"] as? Bool == true } }
    var folders: [(String, Int)] {
        var counts: [String: Int] = [:]
        for f in all { counts[top(f), default: 0] += 1 }
        return counts.sorted { $0.value > $1.value }.map { ($0.key, $0.value) }
    }
    var body: some View {
        HSplitView {
            VStack(alignment: .leading, spacing: 12) {
                Text(pageName("Review")).font(.title.bold())
                Text(T("After a chat or a meeting, Carry asks you about what seems worth keeping.",
                       "Bir sohbetten ya da toplantıdan sonra Carry saklanmaya değer görünenleri size sorar."))
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                if model.pendingReview > 0 {
                    Button { model.page = "Proposals" } label: {
                        Label(T("\(model.pendingReview) change proposal(s) wait for your answer", "\(model.pendingReview) değişiklik önerisi cevabınızı bekliyor"), systemImage: "exclamationmark.bubble")
                            .frame(maxWidth: .infinity, alignment: .leading).padding(10).background(Color.orange.opacity(0.1)).clipShape(RoundedRectangle(cornerRadius: 8))
                    }.buttonStyle(.plain)
                }
                if all.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        Label(T("Nothing to review", "İncelenecek bir şey yok"), systemImage: "checkmark.circle").font(.headline).foregroundStyle(.green)
                        Text(T("New drafts appear here after your chats and your assistants' work.", "Sohbetlerinizden ve toplantılarınızdan sonra Carry'nin sorduğu maddeler burada görünür.")).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }.padding(.top, 20)
                    Spacer()
                } else {
                    if folders.count > 1 {
                        Picker(T("Folder", "Klasör"), selection: $folder) {
                            Text(T("All folders (\(all.count))", "Tüm klasörler (\(all.count))")).tag("")
                            ForEach(folders, id: \.0) { Text("\(folderLabel($0.0.isEmpty ? "(root)" : $0.0)) (\($0.1))").tag($0.0) }
                        }.onChange(of: folder) { picked = [] }
                    }
                    if !bulk.isEmpty {
                        FlowLayout {
                            Button(T("Approve all (\(bulk.count))…", "Hepsini onayla (\(bulk.count))…")) { confirmAll = true }.buttonStyle(.borderedProminent)
                            Button(picked.count == bulk.count ? T("Clear selection", "Seçimi temizle") : T("Select all", "Tümünü seç")) {
                                picked = picked.count == bulk.count ? [] : Set(bulk.map { str($0, "path") })
                            }.buttonStyle(.link)
                        }
                    }
                    List {
                        ForEach(drafts.map { str($0, "path") }, id: \.self) { path in
                            let f = drafts.first { str($0, "path") == path } ?? [:]
                            HStack(alignment: .top, spacing: 10) {
                                if f["approvable"] as? Bool == true {
                                    Button { if picked.contains(path) { picked.remove(path) } else { picked.insert(path) } } label: {
                                        Image(systemName: picked.contains(path) ? "checkmark.square.fill" : "square").font(.title3).foregroundStyle(picked.contains(path) ? Color.accentColor : .secondary)
                                    }.buttonStyle(.plain).help(T("Select", "Seç"))
                                } else {
                                    Image(systemName: "checklist").font(.title3).foregroundStyle(.orange).help(T("Decide item by item", "Madde madde karar ver"))
                                }
                                Button { model.openNote(path) } label: {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(displayTitle(f)).fontWeight(.medium).lineLimit(2)
                                        HStack { Text(folderLabel(str(f, "folder", "(root)"))); Spacer(); Text(ago(num(f, "modified"))) }.font(.caption).foregroundStyle(.secondary)
                                    }.contentShape(Rectangle())
                                }.buttonStyle(.plain)
                            }.padding(.vertical, 3)
                            .listRowBackground(str(model.note, "path", "") == path ? Color.accentColor.opacity(0.15) : Color.clear)
                        }
                    }.listStyle(.inset)
                    if !picked.isEmpty {
                        HStack {
                            Text(T("\(picked.count) selected", "\(picked.count) seçili")).fontWeight(.medium)
                            Spacer()
                            Button(T("Approve selected", "Seçilenleri onayla")) { model.approveMany(Array(picked)) { picked = [] } }.buttonStyle(.borderedProminent)
                        }.padding(10).background(Color.accentColor.opacity(0.08)).clipShape(RoundedRectangle(cornerRadius: 8))
                    }
                }
                if !unsure.isEmpty { unsureList }
            }.padding(18).frame(minWidth: 300, idealWidth: 360, maxWidth: 460)
            NoteView(model: model).frame(minWidth: 380, idealWidth: 480, maxWidth: .infinity)
        }
        .confirmationDialog(T("Approve \(bulk.count) drafts?", "\(bulk.count) taslak onaylansın mı?"), isPresented: $confirmAll) {
            Button(T("Approve all", "Hepsini onayla")) { model.approveMany(bulk.map { str($0, "path") }) }
        } message: {
            Text(T("Their draft mark is removed; the text does not change. Approve only what you trust without reading.",
                   "Taslak işaretleri kaldırılır; metin değişmez. Yalnızca okumadan güvendiğiniz taslakları onaylayın."))
        }
        .onAppear { openFirst(); loadUnsure() }
        .onChange(of: all.count) { openFirst() }  // the list may arrive after the page opens
        .onChange(of: model.reviewChanged) { loadUnsure() }
    }
    /// Items passed as unsure stay here after their recap left Review: right or wrong, once known.
    var unsureList: some View {
        DisclosureGroup(isExpanded: $showUnsure) {
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(Array(unsure.enumerated()), id: \.offset) { _, it in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(str(it, "statement")).font(.callout).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                            HStack(spacing: 6) {
                                Button { model.openNote(str(it, "path")) } label: { Text(unsureOrigin(it)).lineLimit(1) }
                                    .buttonStyle(.link).font(.caption).help(T("Open the recap", "Özeti aç"))
                                Spacer()
                                Button(T("Right", "Doğru")) { settle(it, "accept") }.controlSize(.small)
                                    .help(T("Saved as settled: the unsure mark goes from the daily note.", "Kesin olarak kaydedilir: günlük nottaki şüpheli işareti kalkar."))
                                Button(T("Wrong", "Yanlış")) { settle(it, "reject") }.controlSize(.small)
                                    .help(T("It goes from the daily note.", "Günlük nottan silinir."))
                            }
                        }
                        Divider()
                    }
                }.padding(.top, 6)
            }.frame(maxHeight: 260)
        } label: {
            Label(T("Not sure (\(unsure.count))", "Emin olmadıklarınız (\(unsure.count))"), systemImage: "questionmark.circle").foregroundStyle(.orange).fontWeight(.medium)
        }
    }
    func unsureOrigin(_ it: [String: Any]) -> String {
        let topic = str(it, "topic", "")
        let from = !topic.isEmpty ? topic : (it["meeting"] as? Bool == true ? T("A meeting", "Bir toplantı") : T("A chat", "Bir sohbet"))
        return from + " · " + dayLabel(str(it, "day", ""))
    }
    func loadUnsure() {
        guard !model.workspace.isEmpty else { return }
        model.run("digest_unsure", ["source_id": model.vaultSource], quiet: true) { v in unsure = v["items"] as? [[String: Any]] ?? [] }
    }
    func settle(_ it: [String: Any], _ decision: String) {
        let path = str(it, "path"), source = model.vaultSource
        model.request("digest_settle", ["path": path, "source_id": source, "item": str(it, "id"), "decision": decision], clearError: true, quiet: false, orElse: nil) { v in
            model.loadWork(); model.discoverSuggestions()
            if str(model.note, "path", "") == path { model.digestEpoch += 1; model.reloadNote() }  // its counts on the right change too
            model.decided(v, path: path, source: source, notice: decision == "accept"
                          ? T("Saved as settled; the unsure mark is gone from the daily note.", "Kesin olarak kaydedildi; günlük nottaki şüpheli işareti kalktı.")
                          : T("Removed from the daily note.", "Günlük nottan silindi."))
        }
    }
    func openFirst() {
        let paths = Set(all.map { str($0, "path") })
        if !paths.contains(str(model.note, "path", "")), let first = all.first { model.openNote(str(first, "path")) }
    }
}

/// A chat digest, item by item, each asked as a question: what was said, what Carry would save
/// from it, is that right? Accept, fix, reject (saved nowhere) or pass (not sure: saved marked
/// unsure). Items already recorded, done or dropped need no decision and stay folded. Saved items
/// go to the log of the day they were said.
struct DigestItemsView: View {
    @ObservedObject var model: Model
    let path: String
    var meeting = false
    @State private var items: [[String: Any]] = []
    @State private var chat: [String: Any] = [:]
    @State private var editing = ""
    @State private var fixed = ""
    @State private var showFolded = false
    /// One question at a time, with its keyboard shortcuts (the default), or every question at once.
    @AppStorage("reviewOneByOne") private var oneByOne = true
    /// Shortcuts only on the Review page with one question shown: on the Notes page its search field
    /// takes ⌘⌫ and ⌘→, and with every card shown a shortcut would not say which one it answers.
    var keys: Bool { oneByOne && model.page == "Review" && editing.isEmpty }
    /// Items given here show at once (a preview); otherwise they load when the view appears.
    init(model: Model, path: String, meeting: Bool = false, items: [[String: Any]] = [], chat: [String: Any] = [:]) {
        _model = ObservedObject(wrappedValue: model); self.path = path; self.meeting = meeting
        _items = State(initialValue: items); _chat = State(initialValue: chat)
    }
    var open: [[String: Any]] { items.filter { str($0, "decision", "") == "" } }
    /// What one click accepts, as `digest.accept_all` does: every waiting item but the conflicts, the
    /// items marked To review and a statement that waits twice, which need the owner to choose.
    var plain: [[String: Any]] {
        let ids = open.map { str($0, "id") }
        return open.filter { it in !["conflict", "review"].contains(str(it, "section")) && ids.filter { $0 == str(it, "id") }.count == 1 }
    }
    func isOpenItem(_ it: [String: Any]) -> Bool { ["open item", "açık iş"].contains(str(it, "kind", "").lowercased()) }
    func isConflict(_ it: [String: Any]) -> Bool { str(it, "section") == "conflict" }
    /// What the title above does not say already: the assistant when the title is the chat's own
    /// name ("Mac mini yedekleme planı · 20 Ekim"), and the chat's first message.
    @ViewBuilder var origin: some View {
        if !chat.isEmpty && str(chat, "kind") != "meeting" {
            VStack(alignment: .leading, spacing: 3) {
                let client = str(chat, "client", "")
                let name = client == "claude" ? "Claude" : client == "codex" ? "Codex" : client.capitalized
                if str(chat, "topic", "") != "" && !client.isEmpty {
                    Text(T("A \(name) chat", "\(name) sohbeti")).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                }
                if str(chat, "first", "") != "" {
                    Text(T("It began with: ", "Sohbet şöyle başlamıştı: ") + "“" + str(chat, "first") + "”").font(.callout).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                }
            }
        }
    }
    var decided: [[String: Any]] { items.filter { ["accepted", "fixed", "skipped", "unsure"].contains(str($0, "decision", "")) } }
    var unsure: Int { items.filter { str($0, "decision", "") == "unsure" }.count }
    var folded: [[String: Any]] { items.filter { str($0, "decision", "") == "folded" } }
    func sectionName(_ key: String) -> String {
        switch key {
        case "conflict": return T("Conflicts with a note", "Bir notla çelişiyor")
        case "review": return T("May have been withdrawn later", "Sonradan geri alınmış olabilir")
        case "resolved": return T("Apparently done", "Yapılmış görünüyor")
        case "dropped": return T("Apparently dropped", "Vazgeçilmiş görünüyor")
        case "known": return T("Already recorded", "Zaten kayıtlı")
        default: return T("New", "Yeni")
        }
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            origin
            Label(open.isEmpty ? T("Every item is decided.", "Tüm maddeler karara bağlandı.")
                               : (meeting ? T("\(open.count) item(s) from this meeting wait for your answer.", "Bu toplantıdan \(open.count) madde cevabınızı bekliyor.")
                                       : T("\(open.count) item(s) from this chat wait for your answer.", "Bu sohbetten \(open.count) madde cevabınızı bekliyor.")),
                  systemImage: "checklist").foregroundStyle(.orange).fontWeight(.medium)
            if !open.isEmpty {
                Text(T("Right: save it. Wrong in a detail: fix it. Not right at all: reject it, and it is saved nowhere. Not sure: pass, and it is saved marked unsure.",
                       "Doğruysa kaydedin, bir yeri yanlışsa düzeltin, hiç doğru değilse reddedin: hiçbir yere yazılmaz. Emin değilseniz pas geçin: “şüpheli” işaretiyle yazılır."))
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if oneByOne, let first = open.first {
                HStack {
                    Text(T("Question \(decided.count + 1) of \(decided.count + open.count)", "Soru \(decided.count + 1) / \(decided.count + open.count)"))
                        .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    Spacer()
                    if open.count > 1 { Button(T("Show all", "Hepsini göster")) { oneByOne = false }.buttonStyle(.link).font(.caption) }
                }
                card(first)
            } else if !open.isEmpty {
                if open.count > 1 {
                    HStack { Spacer(); Button(T("One at a time", "Tek tek sor")) { oneByOne = true }.buttonStyle(.link).font(.caption) }
                }
                // By position: a statement that waits twice has one id (see `plain`).
                ForEach(Array(open.enumerated()), id: \.offset) { _, it in card(it) }
                // After the questions, not before them: one click should follow reading, not replace it.
                if plain.count > 1 {
                    VStack(alignment: .leading, spacing: 4) {
                        Button(T("All \(plain.count) are right, save them", "\(plain.count) maddenin hepsi doğru, kaydet")) { acceptAll() }
                        if plain.count < open.count {
                            Text(T("Conflicts with your notes and items marked To review stay for you to choose.", "Notlarınızla çelişenler ve İncelenecek maddeler sizin seçmeniz için kalır.")).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            }
            if !decided.isEmpty {
                Text(unsure > 0 ? T("\(decided.count) decided, \(unsure) of them marked unsure", "\(decided.count) madde karara bağlandı; \(unsure) tanesi şüpheli")
                                : T("\(decided.count) decided", "\(decided.count) madde karara bağlandı")).font(.caption).foregroundStyle(.secondary)
            }
            if !folded.isEmpty {
                DisclosureGroup(isExpanded: $showFolded) {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(folded.map { str($0, "id") }, id: \.self) { id in
                            Text(foldedLine(folded.first { str($0, "id") == id } ?? [:])).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        }
                    }.padding(.top, 4)
                } label: {
                    Text(T("\(folded.count) need no decision (already recorded, done or dropped)", "\(folded.count) madde karar gerektirmiyor (zaten kayıtlı, yapılmış ya da vazgeçilmiş)")).font(.callout)
                }
            }
        }
        .onAppear(perform: load)
    }
    /// Only what changes the question: a conflict, an item that may have been taken back, a related note.
    @ViewBuilder func header(_ it: [String: Any]) -> some View {
        let related = str(it, "match", "") != "" && !isConflict(it) && str(it, "match_text", "") == ""
        if isConflict(it) || str(it, "section") == "review" || related {
            HStack(spacing: 6) {
                if isConflict(it) { Badge(text: T("Conflicts with your note", "Notunuzla çelişiyor"), color: .red) }
                if str(it, "section") == "review" { Badge(text: T("May have been taken back later in the chat", "Sohbetin ilerisinde vazgeçilmiş olabilir"), color: .orange) }
                if related { Text("↔ " + str(it, "match").trimmingCharacters(in: CharacterSet(charactersIn: "[]"))).font(.caption).foregroundStyle(.secondary) }
            }
        }
    }
    /// One thing that was said, as a chat bubble: who, where ("· exchange 3", "· line 12"), the words.
    @ViewBuilder func spoken(_ who: String, _ text: String, _ it: [String: Any]? = nil, mine: Bool = false) -> some View {
        let unit = str(it ?? [:], "unit", "exchange") == "segment" ? T(" · line ", " · satır ") : T(" · exchange ", " · mesaj ")
        let at: String = it != nil && str(it ?? [:], "exchange", "") != "" ? unit + str(it ?? [:], "exchange") : ""
        VStack(alignment: .leading, spacing: 3) {
            Text(who + at).font(.caption).foregroundStyle(.secondary)
            Text("“" + text + "”").font(.callout).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                .padding(.horizontal, 10).padding(.vertical, 7)
                .background((mine ? Color.accentColor : Color.secondary).opacity(mine ? 0.10 : 0.08))
                .clipShape(RoundedRectangle(cornerRadius: 10))
        }
    }
    /// What was said that the item comes from: "You said …", or what the owner wrote and "The
    /// assistant answered …" when the assistant's words carry it. Nothing when the digest kept no quote.
    @ViewBuilder func said(_ it: [String: Any]) -> some View {
        let quote = str(it, "quote", "")
        if !quote.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                if meeting {
                    spoken(T("In the meeting it was said", "Toplantıda şöyle geçti"), quote, it)
                } else if str(it, "speaker", "") == "assistant" {
                    if str(it, "asked", "") != "" {
                        // The owner's message of that exchange is often not a question ("Fine, let's move to B2").
                        spoken(T("You wrote", "Siz şunu yazmıştınız"), str(it, "asked"), mine: true)
                        spoken(T("The assistant answered", "Asistan şöyle cevap vermişti"), quote, it)
                    } else {
                        spoken(T("The assistant said", "Asistan şöyle demişti"), quote, it)
                    }
                } else {
                    spoken(T("You said", "Siz şöyle demiştiniz"), quote, it, mine: true)
                }
            }
        }
    }
    /// The question's middle: "So I am saving this decision:", the kind in plain words. A conflict
    /// puts the chat's side against the note's instead.
    func saving(_ it: [String: Any]) -> String {
        if isConflict(it) { return meeting ? T("The meeting says:", "Toplantıya göre:") : T("The chat says:", "Sohbete göre:") }
        let what: (String, String)
        switch str(it, "kind", "").lowercased() {
        case "decision", "karar": what = ("this decision", "şu kararı")
        case "fact", "olgu": what = ("this fact", "şu bilgiyi")
        case "preference", "tercih": what = ("this preference of yours", "şu tercihinizi")
        case "open item", "açık iş": what = ("this as work still to do", "şunu yapılacak iş olarak")
        default: what = ("this", "şunu")
        }
        if str(it, "quote", "") != "" { return T("So I am saving \(what.0):", "Bu yüzden \(what.1) kaydediyorum:") }
        let upper = what.1.prefix(1).uppercased() + String(what.1.dropFirst())
        return T("I am saving \(what.0):", upper + " kaydediyorum:")
    }
    @ViewBuilder func caveat(_ text: String) -> some View {
        Label(text, systemImage: "exclamationmark.circle").font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
    }
    @ViewBuilder func buttons(_ it: [String: Any]) -> some View {
        let id = str(it, "id")
        let save = keys ? KeyboardShortcut(.return, modifiers: .command) : nil
        let fix = keys ? KeyboardShortcut("e", modifiers: .command) : nil
        let pass = keys ? KeyboardShortcut(.rightArrow, modifiers: .command) : nil
        let reject = keys ? KeyboardShortcut(.delete, modifiers: .command) : nil
        if editing == id {
            FlowLayout(spacing: 8) {
                Button(T("Save it like this", "Böyle kaydet")) { decide(id, "fix", fixed) }.buttonStyle(.borderedProminent)
                    .disabled(fixed.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty).keyboardShortcut(.return, modifiers: .command).help("⌘↩")
                Button(T("Cancel", "Vazgeç")) { editing = "" }
            }
        } else {
            let saved = isOpenItem(it) ? T("It goes to the daily note and stays in your work on Home until you mark it done.", "Günlük nota yazılır ve Bitti diyene kadar ana sayfada İşleriniz listesinde durur.")
                                       : T("It goes to that day's daily note.", "O günün günlük notuna yazılır.")
            let unsure = T("It is saved marked unsure, so your assistant does not take it as settled. It does not join your work on Home.",
                           "“Şüpheli” işaretiyle yazılır; asistanınız onu kesin bilgi saymaz. Ana sayfadaki İşleriniz listesine girmez.")
            VStack(alignment: .leading, spacing: 6) {
                Text(isConflict(it) ? T("Which one is right?", "Hangisi doğru?") : T("Is this right?", "Doğru mu?")).fontWeight(.semibold)
                FlowLayout(spacing: 8) {
                    if isConflict(it) {
                        // Carry never edits the note: the chat's side goes to the daily note, the note stays as it is.
                        Button(meeting ? T("The meeting's", "Toplantıdaki") : T("The chat's", "Sohbetteki")) { decide(id, "accept") }.buttonStyle(.borderedProminent)
                            .keyboardShortcut(save).help(T("Saved to the daily note; your note stays as it is until you change it.", "Günlük nota yazılır; notunuz siz değiştirene kadar olduğu gibi kalır."))
                        Button(T("The note's", "Nottaki")) { decide(id, "reject", notice: T("Your note stays as it is; this was saved nowhere.", "Notunuz olduğu gibi kaldı; bu hiçbir yere yazılmadı.")) }
                            .keyboardShortcut(reject).help(T("Nothing is saved; your note stays as it is.", "Hiçbir şey yazılmaz; notunuz olduğu gibi kalır."))
                        Button(T("Fix…", "Düzelt…")) { editing = id; fixed = str(it, "statement") }
                            .keyboardShortcut(fix).help(T("Write what is right, then save it.", "Doğrusunu yazın, öyle kaydedilsin."))
                        Button(T("Not sure", "Emin değilim")) { decide(id, "pass") }.keyboardShortcut(pass).help(unsure)
                    } else {
                        Button(T("Right, save it", "Doğru, kaydet")) { decide(id, "accept") }.buttonStyle(.borderedProminent).keyboardShortcut(save).help(saved)
                        Button(T("Fix…", "Düzelt…")) { editing = id; fixed = str(it, "statement") }
                            .keyboardShortcut(fix).help(T("Correct the text, then save it.", "Metni düzeltin, öyle kaydedilsin."))
                        Button(T("Not sure, pass", "Emin değilim, pas geç")) { decide(id, "pass") }.keyboardShortcut(pass).help(unsure)
                        Button(T("Wrong, reject", "Yanlış, reddet")) { decide(id, "reject") }
                            .keyboardShortcut(reject).help(T("It is saved nowhere.", "Hiçbir yere yazılmaz."))
                    }
                }
                if keys {
                    Text(isConflict(it) ? T("⌘↩ the chat's · ⌘⌫ the note's · ⌘E fix · ⌘→ not sure", "⌘↩ sohbetteki · ⌘⌫ nottaki · ⌘E düzelt · ⌘→ emin değilim")
                                        : T("⌘↩ save · ⌘E fix · ⌘→ pass · ⌘⌫ reject", "⌘↩ kaydet · ⌘E düzelt · ⌘→ pas geç · ⌘⌫ reddet"))
                        .font(.caption).foregroundStyle(.tertiary)
                }
            }
        }
    }
    /// Both sides of a conflict: what the chat said and what the note says, with a way to open the note.
    /// A related note that was checked and is not a conflict gets the same view, in a calm colour.
    @ViewBuilder func noteSide(_ it: [String: Any]) -> some View {
        let name = str(it, "match").trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        let conflict = str(it, "section") == "conflict"
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(conflict ? T("Your note says", "Notunuzda yazan") : T("Related note (checked: not a conflict)", "İlgili not (kontrol edildi: çelişki değil)"))
                    .font(.caption.weight(.semibold)).foregroundStyle(conflict ? .red : .secondary)
                Text(name).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                Spacer()
                if str(it, "match_path", "") != "" {
                    Button(T("Open note", "Notu aç")) { model.openNote(str(it, "match_path")) }.buttonStyle(.link).font(.caption)
                }
            }
            Text(str(it, "match_text", "") != "" ? str(it, "match_text") : T("(Carry could not find the line; open the note.)", "(Carry satırı bulamadı; notu aç.)"))
                .font(.callout).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            if str(it, "why", "") != "" {
                Text((conflict ? T("Why it conflicts: ", "Neden çelişiyor: ") : T("Why: ", "Neden: ")) + str(it, "why"))
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }.padding(10).frame(maxWidth: .infinity, alignment: .leading)
        .background((conflict ? Color.red : Color.secondary).opacity(0.06)).clipShape(RoundedRectangle(cornerRadius: 8))
    }
    /// One question: what was said, what Carry would save (the strongest line), the caveats, the answers.
    /// Neutral by default: orange marks only a caveat, red only a conflict.
    @ViewBuilder func card(_ it: [String: Any]) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            header(it)
            said(it)
            VStack(alignment: .leading, spacing: 4) {
                Text(saving(it)).font(.callout).foregroundStyle(.secondary)
                if editing == str(it, "id") {
                    TextField(T("Corrected text", "Düzeltilmiş metin"), text: $fixed, axis: .vertical).textFieldStyle(.roundedBorder).font(.title3)
                } else {
                    Text(str(it, "statement")).font(.title3).fontWeight(.semibold).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                }
            }
            if str(it, "tag").contains(" · ") {
                caveat(T("This was the assistant's suggestion or result; you had not confirmed it.", "Bu asistanın önerisi ya da sonucuydu; siz onaylamamıştınız."))
            }
            if isConflict(it) || (str(it, "match", "") != "" && str(it, "match_text", "") != "") { noteSide(it) }
            buttons(it)
        }.padding(14).frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(nsColor: .controlBackgroundColor)).clipShape(RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder((isConflict(it) ? Color.red.opacity(0.35) : Color.secondary.opacity(0.2)), lineWidth: 1))
    }
    func foldedLine(_ it: [String: Any]) -> String { "• " + sectionName(str(it, "section")) + ": " + str(it, "statement") }
    func load() {
        model.run("digest_items", ["path": path, "source_id": model.noteSource], quiet: true) { v in
            items = v["items"] as? [[String: Any]] ?? []; chat = v["chat"] as? [String: Any] ?? [:]
        }
    }
    /// A decision taken meanwhile elsewhere (the CLI, another window) shows the list as it is now.
    func failed(_ e: Error) {
        model.error = e.localizedDescription
        if ["item_already_decided", "item_not_found"].contains((e as? UIError)?.message ?? "") { load(); model.reloadNote() }
    }
    func acceptAll() {
        let next = model.nextDraft(after: path)
        let source = model.noteSource
        model.request("digest_accept_all", ["path": path, "source_id": source], clearError: true, quiet: false, orElse: failed) { v in
            let accepted = Int(num(v, "accepted"))
            model.loadWork(); model.discoverSuggestions()
            if v["done"] as? Bool == true {
                model.loadVault()
                model.decided(v, path: path, source: source, notice: T("\(accepted) item(s) accepted; the draft left Review.", "\(accepted) madde kabul edildi; taslak İncele'den çıktı."))
                if let next { model.openNote(next) } else { model.reloadNote() }
            } else {
                load(); model.reloadNote()
                model.decided(v, path: path, source: source, notice: T("\(accepted) item(s) accepted. The others wait for your choice.", "\(accepted) madde kabul edildi. Kalanlar sizin seçiminizi bekliyor."))
            }
        }
    }
    /// What the owner answered in this recap, the answer just given included: "4 saved, 1 unsure, 1 rejected".
    func summary(adding decision: String) -> String {
        var counts = ["saved": 0, "unsure": 0, "rejected": 0]
        let kind = ["accepted": "saved", "fixed": "saved", "accept": "saved", "fix": "saved", "unsure": "unsure", "pass": "unsure", "skipped": "rejected", "reject": "rejected"]
        for d in decided.map({ str($0, "decision") }) + [decision] { if let k = kind[d] { counts[k, default: 0] += 1 } }
        var parts: [String] = []
        if counts["saved"]! > 0 { parts.append(T("\(counts["saved"]!) saved", "\(counts["saved"]!) kaydedildi")) }
        if counts["unsure"]! > 0 { parts.append(T("\(counts["unsure"]!) unsure", "\(counts["unsure"]!) şüpheli")) }
        if counts["rejected"]! > 0 { parts.append(T("\(counts["rejected"]!) rejected", "\(counts["rejected"]!) reddedildi")) }
        return parts.joined(separator: ", ")
    }
    func decide(_ id: String, _ decision: String, _ text: String? = nil, notice: String? = nil) {
        var fields: [String: Any] = ["path": path, "source_id": model.noteSource, "item": id, "decision": decision]
        if let text { fields["text"] = text }
        let next = model.nextDraft(after: path)
        let source = model.noteSource
        let total = summary(adding: decision)
        model.request("digest_decide", fields, clearError: true, quiet: false, orElse: failed) { v in
            editing = ""
            let logged = str(v, "logged", "")
            model.loadWork(); model.discoverSuggestions()
            if v["done"] as? Bool == true {
                model.loadVault()
                // The whole recap at a glance before the next one opens.
                let said = meeting ? T("Every item of this meeting is answered: \(total).", "Bu toplantının tüm maddeleri cevaplandı: \(total).")
                                   : T("Every item of this chat is answered: \(total).", "Bu sohbetin tüm maddeleri cevaplandı: \(total).")
                model.decided(v, path: path, source: source, notice: said + (next == nil ? "" : T(" The next recap is open.", " Sıradaki özet açıldı.")))
                if let next { model.openNote(next) } else { model.reloadNote() }
            } else {
                load(); model.reloadNote()
                let said = notice ?? (str(v, "decision") == "skipped" ? T("Rejected; it was saved nowhere.", "Reddedildi; hiçbir yere yazılmadı.")
                                      : logged.isEmpty ? "" : savedNotice(logged, unsure: str(v, "decision") == "unsure"))
                if !said.isEmpty { model.decided(v, path: path, source: source, notice: said) }
            }
        }
    }
}

/// A small button at the top of Home: Review with how many drafts wait, search, a new note.
struct Pill: View {
    let title: String; let icon: String
    var count = 0
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: icon)
                Text(title)
                if count > 0 {
                    Text("\(count)").font(.caption.bold()).padding(.horizontal, 6).padding(.vertical, 1)
                        .background(Color.orange).foregroundStyle(.white).clipShape(Capsule())
                }
            }
            .padding(.horizontal, 12).padding(.vertical, 7).background(Color.secondary.opacity(0.1)).clipShape(Capsule()).contentShape(Capsule())
        }.buttonStyle(.plain)
    }
}

/// The setup checklist, only while something needs doing; a working setup says nothing.
struct StatusSummary: View {
    @ObservedObject var model: Model
    var index: [String: Any] { model.snapshot["index"] as? [String: Any] ?? [:] }
    // An index catching up with the last edits is working, not a problem.
    var ready: Bool { ["fresh", "stale"].contains(str(index, "state")) && model.anyAssistantConnected && !model.localSources.isEmpty }
    var body: some View {
        if !ready { SetupChecklist(model: model) }
    }
}

struct Overview: View {
    @ObservedObject var model: Model
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                if model.snapshot.isEmpty {
                    PageIntro(icon: "tray.full", title: T("Welcome to Carry", "Carry'ye hoş geldiniz"),
                              text: T("Carry connects your AI assistant to your knowledge base.", "Carry, yapay zekâ asistanınızı bilgi bankanıza bağlar."))
                    Button(T("Start setup", "Kuruluma başla")) { model.startOnboarding() }.buttonStyle(.borderedProminent).controlSize(.large)
                } else {
                    Text(Date(), format: .dateTime.weekday(.wide).day().month(.wide)).font(.subheadline.weight(.medium)).foregroundStyle(Desk.green)
                    Text(T("Today’s work", "Bugünün işleri")).font(.system(size:36,design:.serif))
                    FlowLayout(spacing: 8) {
                        Pill(title: T("Review", "İncele"), icon: "checkmark.circle", count: model.reviewFiles.count) { model.page = "Review" }
                        Pill(title: T("Search notes", "Notlarda ara"), icon: "magnifyingglass") { model.page = "Search" }
                        Pill(title: T("New note", "Yeni not"), icon: "square.and.pencil") { model.showNewNote = true }
                    }
                    SuggestionList(model: model)
                    StatusSummary(model: model)
                    WorkList(model: model)
                }
            }.padding(30).frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// "Today", "Yesterday" or "19 Oct" for a day (the first ten characters of an ISO date).
func dayLabel(_ iso: String) -> String {
    let parse = DateFormatter(); parse.locale = Locale(identifier: "en_US_POSIX"); parse.dateFormat = "yyyy-MM-dd"
    guard let day = parse.date(from: String(iso.prefix(10))) else { return iso }
    if Calendar.current.isDateInToday(day) { return T("Today", "Bugün") }
    if Calendar.current.isDateInYesterday(day) { return T("Yesterday", "Dün") }
    let out = DateFormatter(); out.locale = Lang.locale; out.setLocalizedDateFormatFromTemplate("d MMM")
    return out.string(from: day)
}

/// "Saved to the daily note of 18 October." for `log/2026-10-18.md`, in the words of the Notes
/// page rather than the file's path; today and yesterday by name.
func savedNotice(_ logged: String, unsure: Bool = false) -> String {
    let parse = DateFormatter(); parse.locale = Locale(identifier: "en_US_POSIX"); parse.dateFormat = "yyyy-MM-dd"
    guard let day = parse.date(from: URL(fileURLWithPath: logged).deletingPathExtension().lastPathComponent) else {
        return unsure ? T("Saved to \(logged), marked unsure.", "\(logged) dosyasına şüpheli olarak kaydedildi.") : T("Saved to \(logged).", "\(logged) dosyasına kaydedildi.")
    }
    let out = DateFormatter(); out.locale = Lang.locale; out.setLocalizedDateFormatFromTemplate("d MMMM")
    let en: String, tr: String
    if Calendar.current.isDateInToday(day) { en = "today's daily note"; tr = "Bugünün günlük notuna" }
    else if Calendar.current.isDateInYesterday(day) { en = "yesterday's daily note"; tr = "Dünün günlük notuna" }
    else { let d = out.string(from: day); en = "the daily note of \(d)"; tr = "\(d) günlük notuna" }
    return unsure ? T("Saved to \(en), marked unsure.", "\(tr) şüpheli olarak kaydedildi.") : T("Saved to \(en).", "\(tr) kaydedildi.")
}

/// Opens what a work row or badge points at: a Trello card in the browser, a note in Carry.
@MainActor func openWork(_ model: Model, _ target: [String: Any]) {
    if let url = target["url"] as? String, !url.isEmpty, let link = URL(string: url) { NSWorkspace.shared.open(link); return }
    let path = str(target, "path", "")
    guard !path.isEmpty else { return }
    let sid = str(target, "source_id", "")
    model.openNote(path, source: sid.isEmpty ? nil : sid)
}

/// What a suggestion's source is called on its badge.
func suggestionSourceLabel(_ b: [String: Any]) -> String {
    switch str(b, "kind", "") {
    case "trello": return ["Trello", str(b, "board", ""), str(b, "list", "")].filter { !$0.isEmpty }.joined(separator: " · ")
    case "project": return T("\(str(b, "title", "")) project note", "\(str(b, "title", "")) proje notu")
    case "meeting": return T("Meeting · ", "Toplantı · ") + dayLabel(str(b, "day", ""))
    default: return T("Chat · ", "Sohbet · ") + dayLabel(str(b, "day", ""))
    }
}
func jobStateName(_ key: String) -> (String, Color) {
    switch key {
    case "queued": return (T("Queued", "Sırada"), .secondary)
    case "running": return (T("Running", "Çalışıyor"), .blue)
    case "ready": return (T("Result ready", "Sonuç hazır"), .green)
    case "failed": return (T("Failed", "Başarısız"), .red)
    case "stopped": return (T("Stopped", "Durduruldu"), .secondary)
    case "interrupted": return (T("Interrupted", "Kesildi"), .orange)
    default: return (key, .secondary)
    }
}
/// Why a run ended without a result, or why Start was refused, in plain words.
func jobErrorText(_ code: String) -> String {
    if code.hasPrefix("assistant_error") {
        return T("The assistant reported an error. Check that Claude Code is signed in, then start again.",
                 "Asistan hata bildirdi. Claude Code'da oturumunuzun açık olduğunu kontrol edip yeniden başlatın.")
    }
    switch code {
    case "assistant_timeout": return T("The assistant did not answer in time. Nothing was produced.", "Asistan süresinde yanıt vermedi. Bir sonuç üretilmedi.")
    case "assistant_not_found", "assistant_failed": return T("The assistant could not be started on this Mac.", "Asistan bu Mac'te başlatılamadı.")
    case "reply_unparseable", "reply_without_draft", "reply_without_sources", "reply_cites_unknown_source":
        return T("The assistant's answer could not be checked against the sources, so it is not shown.", "Asistanın yanıtı kaynaklarla doğrulanamadı; bu yüzden gösterilmiyor.")
    case "reply_has_unknown_figure":
        return T("The assistant's answer held a figure that is not in your notes, so it is not shown.", "Asistanın yanıtında notlarınızda olmayan bir rakam vardı; bu yüzden gösterilmiyor.")
    case "process_gone": return T("The run was cut off before it finished. It is not started again by itself.", "Çalışma bitmeden kesildi. Kendiliğinden yeniden başlatılmaz.")
    case "suggestion_changed": return T("The sources changed, so the card was updated. Check it and start again.", "Kaynaklar değişti; kart güncellendi. Yeniden bakıp başlatın.")
    case "suggestion_gone": return T("This is no longer waiting: its sources changed.", "Bu iş artık beklemiyor: kaynakları değişti.")
    case "suggestion_source_unreachable": return T("Trello could not be reached to check the card, so nothing was started.", "Kartı kontrol etmek için Trello'ya ulaşılamadı; bu yüzden bir şey başlatılmadı.")
    case "job_no_assistant": return T("No assistant is connected: connect Claude Code under Settings › Assistants.", "Bağlı asistan yok: Ayarlar › Asistanlar bölümünden Claude Code'u bağlayın.")
    case "job_another_running": return T("Another job is running. Start this one when it ends.", "Başka bir iş çalışıyor. O bitince bunu başlatabilirsiniz.")
    case "invalid_suggestion_options": return T("These choices cannot be saved: at least one source has to stay.", "Bu seçenekler kaydedilemiyor: en az bir kaynak kalmalı.")
    default: return T("The run could not be completed.", "Çalışma tamamlanamadı.")
    }
}
/// What a draft is called by its form: on the card ("Output · …"), in Edit and on the result.
func draftFormatName(_ key: String) -> String {
    switch key {
    case "summary": return T("Status summary with sources", "Kaynaklı durum özeti")
    case "bullets": return T("Status summary as a list", "Madde madde durum özeti")
    case "message": return T("Short message draft, ready to send", "Gönderilmeye hazır kısa mesaj taslağı")
    case "email": return T("E-mail draft", "E-posta taslağı")
    case "report": return T("Short report draft", "Kısa rapor taslağı")
    case "checklist": return T("Checklist", "Kontrol listesi")
    case "reply": return T("Reply draft", "Yanıt taslağı")
    case "comparison": return T("Comparison with sources", "Kaynaklı karşılaştırma")
    case "table": return T("Table of differences with sources and days", "Kaynak ve tarihleriyle fark tablosu")
    case "review": return T("Risk review with next steps", "Sonraki adımlarıyla risk değerlendirmesi")
    default: return key
    }
}
func suggestionKindName(_ key: String) -> String {
    switch key {
    case "status_summary": return T("status summaries", "durum özetleri")
    case "follow_up": return T("follow-up messages", "takip mesajları")
    case "commitment": return T("things you said you would prepare", "üstlendiğiniz işler")
    case "decision_compare": return T("decision comparisons", "karar karşılaştırmaları")
    case "risk_review": return T("risk reviews", "risk değerlendirmeleri")
    default: return key
    }
}
/// What a suggestion asks to prepare, from its kind and the work it is about.
func suggestionTitle(_ s: [String: Any]) -> String {
    if let text = s["text"] as? [String: Any] { return str(text, "title", "") }
    let p = str(s, "project", ""), named = !p.isEmpty
    switch str(s, "kind", "") {
    case "follow_up": return named ? T("Prepare a follow-up message for \(p)", "\(p) için takip mesajı hazırla") : T("Prepare a follow-up message", "Takip mesajı hazırla")
    case "commitment":
        if str(s, "purpose", "") == "next_step" { return T("Prepare the next step of \(p)", "\(p) için sıradaki adımı hazırla") }
        return T("Prepare what you promised for \(p)", "\(p) için üstlendiğiniz işi hazırla")
    case "decision_compare": return T("Compare the decisions of \(p) that differ", "\(p) için farklı kararları karşılaştır")
    case "risk_review": return named ? T("Review the risk on \(p)", "\(p) için risk değerlendirmesi hazırla") : T("Review the risk on the overdue delivery", "Geciken teslim için risk değerlendirmesi hazırla")
    default:
        switch Int(num(s, "due_in")) {
        case 0: return T("Prepare a status summary for today's delivery", "Bugünkü teslim için durum özeti hazırla")
        case 1: return T("Prepare a status summary for tomorrow's delivery", "Yarınki teslim için durum özeti hazırla")
        default: let n = Int(num(s, "due_in")); return T("Prepare a status summary for the delivery in \(n) days", "\(n) gün sonraki teslim için durum özeti hazırla")
        }
    }
}
/// Why now, built from what the core found; it says only what the notes show.
func suggestionWhy(_ s: [String: Any]) -> String {
    if let text = s["text"] as? [String: Any] { return str(text, "why", "") }
    let sources = s["sources"] as? [[String: Any]] ?? []
    if str(s, "kind", "") == "status_summary" {
        let open = Int(num(s, "open")), done = Int(num(s, "done")), days = Int(num(s, "due_in"))
        let due = days == 0 ? T("The card is due today.", "Kartın teslimi bugün.") : days == 1 ? T("The card is due tomorrow.", "Kartın teslimi yarın.")
            : T("The card is due in \(days) days.", "Kartın teslimi \(days) gün sonra.")
        let meetingsOnly = !sources.dropFirst().contains { str($0, "kind", "") != "meeting" }
        var items: String
        if open == 0 { items = T("No open item points at it; \(done) marked done.", "Karta bağlı açık madde yok; \(done) madde bitti olarak işaretli.") }
        else if meetingsOnly { items = open == 1 ? T("One item from the meeting is still open.", "Toplantıdan bir açık madde var.") : T("\(open) items from the meeting are still open.", "Toplantıdan \(open) açık madde var.") }
        else { items = open == 1 ? T("One item that points at it is still open.", "Karta bağlı bir açık madde var.") : T("\(open) items that point at it are still open.", "Karta bağlı \(open) açık madde var.") }
        if open > 0 && done > 0 { items += T(" \(done) marked done.", " \(done) madde bitti olarak işaretli.") }
        return due + " " + items
    }
    var parts: [String] = []
    for r in s["reasons"] as? [[String: Any]] ?? [] {
        let meeting = str(r, "origin", "") == "meeting", day = dayLabel(str(r, "day", "")), n = Int(num(r, "count")), days = Int(num(r, "days"))
        switch str(r, "code", "") {
        case "waiting": parts.append(meeting ? T("It was left open in the meeting (\(day)); your notes show no answer yet.", "Toplantıda açık kalmış (\(day)); mevcut notlarda yanıt görünmüyor.")
                                             : T("It was left open in a chat (\(day)); your notes show no answer yet.", "Sohbette açık kalmış (\(day)); mevcut notlarda yanıt görünmüyor."))
        case "waiting_on": parts.append(T("The project note says you are waiting for this; your notes show no answer yet.", "Proje notu bunu beklediğinizi söylüyor; mevcut notlarda yanıt görünmüyor."))
        case "next_action": parts.append(T("The next step depends on it: “\(str(r, "text", ""))”.", "Sıradaki adım buna bağlı: «\(str(r, "text", ""))»."))
        case "promised": parts.append(meeting ? T("You took this on in the meeting (\(day)) and it is still open.", "Bunu toplantıda (\(day)) siz üstlenmişsiniz ve hâlâ açık.")
                                              : T("You took this on in a chat (\(day)) and it is still open.", "Bunu sohbette (\(day)) siz üstlenmişsiniz ve hâlâ açık."))
        case "unblocked": parts.append(T("What it waited for is in: “\(str(r, "text", ""))”.", "Beklenen şey gelmiş: «\(str(r, "text", ""))»."))
        case "figures": parts.append(T("Your notes hold \(n) entries with figures to work from.", "Notlarınızda üzerinde çalışılacak \(n) rakamlı kayıt var."))
        case "decisions_differ":
            let d = (r["days"] as? [String] ?? []).map(dayLabel).joined(separator: ", ")
            parts.append(T("Two accepted decisions on the same matter say different things (\(d)); none says which holds.", "Aynı konuda kabul edilmiş iki karar farklı şeyler söylüyor (\(d)); hangisinin geçerli olduğu yazmıyor."))
        case "review_passed": parts.append(T("Its review day passed \(-days) days ago.", "Gözden geçirme tarihi \(-days) gün önce geçti."))
        case "review_near": parts.append(days == 0 ? T("Its review day is today.", "Gözden geçirme tarihi bugün.") : T("Its review day is in \(days) days.", "Gözden geçirme tarihine \(days) gün var."))
        case "open_checks": parts.append(T("\(n) boxes are still open.", "\(n) kontrol maddesi hâlâ açık."))
        case "still_waiting": parts.append(T("The project still waits for something.", "Proje hâlâ bir şey bekliyor."))
        case "card_overdue": parts.append(T("The card's due day passed \(days) days ago.", "Kartın teslim tarihi \(days) gün önce geçti."))
        case "open_items": parts.append(T("\(n) open items point at it.", "Karta bağlı \(n) açık madde var."))
        default: break
        }
    }
    return parts.joined(separator: " ")
}

/// "I can prepare these for you today": what runs or has a draft, then at most three new suggestions
/// made from the owner's own work, each with why now, its output, its sources and one Start.
struct SuggestionList: View {
    @ObservedObject var model: Model
    var body: some View {
        if !model.suggestionItems.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                Text(T("I can prepare these for you today", "Bugün sizin için hazırlayabilirim")).font(.title3.bold())
                ForEach(model.suggestionItems.indices, id: \.self) { i in SuggestionCard(model: model, s: model.suggestionItems[i]) }
            }
            .background(Color.clear.sheet(isPresented: Binding(get: { !model.editingSuggestion.isEmpty }, set: { if !$0 { model.editingSuggestion = [:]; model.editError = "" } })) {
                SuggestionEditSheet(model: model, s: model.editingSuggestion)
            })
        }
    }
}

struct SuggestionCard: View {
    @ObservedObject var model: Model
    let s: [String: Any]
    var id: String { str(s, "id", "") }
    var run: [String: Any] { s["run"] as? [String: Any] ?? [:] }
    var status: String { str(run, "status", "") }
    var active: Bool { ["queued", "running"].contains(status) }
    var outdated: Bool { s["outdated"] as? Bool == true }
    var sources: [[String: Any]] { s["sources"] as? [[String: Any]] ?? [] }
    var options: [String: Any] { s["options"] as? [String: Any] ?? [:] }
    var leftOut: [String] { options["exclude"] as? [String] ?? [] }
    var assistant: [String: Any] { model.suggestions["assistant"] as? [String: Any] ?? [:] }
    var assistantReady: Bool { assistant["available"] as? Bool == true }
    var proposed: Bool { str(s, "origin", "") == "model" }
    var subtitle: String {
        if str(s, "kind", "") == "status_summary" { return str(s, "title", "") }
        let focus = str(s, "focus", "")
        return proposed || focus.isEmpty || focus == str(s, "project", "") ? "" : "«\(focus)»"
    }
    var output: String {
        if let text = s["text"] as? [String: Any], str(options, "format", "") == str(s, "format", (s["formats"] as? [String] ?? [""]).first ?? "") { return str(text, "deliverable", "") }
        return draftFormatName(str(options, "format", ""))
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: Desk.symbol(str(s,"kind",""))).foregroundStyle(Desk.green)
                Text(suggestionTitle(s)).font(.headline).fixedSize(horizontal: false, vertical: true)
                Spacer()
                if !status.isEmpty {
                    let state = jobStateName(status)
                    HStack(spacing: 5) {
                        if active { ProgressView().controlSize(.small) }
                        Text(state.0).font(.caption.weight(.medium)).foregroundStyle(state.1)
                    }
                }
            }
            if !subtitle.isEmpty { Text(subtitle).font(.callout.weight(.medium)).fixedSize(horizontal: false, vertical: true) }
            Text(suggestionWhy(s)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(T("Output", "Çıktı")).font(.caption.weight(.semibold))
                Text("· " + output).font(.caption).foregroundStyle(.secondary)
                if !str(options, "note", "").isEmpty { Text(T("· with your note", "· notunuzla")).font(.caption).foregroundStyle(.secondary) }
            }
            FlowLayout(spacing: 6) {
                Text(T("Sources", "Kaynaklar")).font(.caption.weight(.semibold)).padding(.vertical, 2)
                ForEach(sources.indices, id: \.self) { i in
                    let out = leftOut.contains(str(sources[i], "ref", ""))
                    Button { openWork(model, sources[i]) } label: {
                        Text(suggestionSourceLabel(sources[i])).font(.caption).lineLimit(1).strikethrough(out).padding(.horizontal, 7).padding(.vertical, 2)
                            .background(Color.secondary.opacity(0.12)).clipShape(Capsule()).opacity(out ? 0.5 : 1)
                    }.buttonStyle(.plain).help(out ? T("Left out of the draft", "Taslağın dışında bırakıldı") : T("Open", "Aç"))
                }
                if proposed {
                    Text(T("proposed by your assistant", "asistanınızın önerisi")).font(.caption).foregroundStyle(.secondary).padding(.vertical, 2)
                        .help(T("Found by your assistant in short passages of this project; its sources and quotes were checked.", "Asistanınız bu projenin kısa pasajlarında buldu; kaynakları ve alıntıları doğrulandı."))
                }
            }
            if s["gone"] as? Bool == true {
                Text(T("Its sources no longer ask for this; this is what was started for it.", "Kaynakları artık bunu gerektirmiyor; bu, onun için başlatılan iş.")).font(.caption).foregroundStyle(.secondary)
            }
            if let refused = model.jobErrors[id] {
                Text(jobErrorText(refused)).font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            } else if ["failed", "interrupted"].contains(status) {
                Text(jobErrorText(str(run, "error", ""))).font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            } else if outdated {
                Text(T("The sources changed after this draft was made. Start again for a draft of what they say now.",
                       "Bu taslak hazırlandıktan sonra kaynaklar değişti. Güncel hali için yeniden başlatın.")).font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            } else if !assistantReady && !active && status != "ready" {
                Text(jobErrorText("job_no_assistant")).font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 10) {
                if active {
                    Button(T("Watch", "İzle")) { model.openThread(str(s, "thread", "")) }.buttonStyle(.borderedProminent)
                    Button(T("Stop", "Durdur")) { model.stopJob(str(run, "id", "")) }
                } else if status == "ready" {
                    if outdated {
                        Button(T("Start again", "Yeniden başlat")) { model.startJob(s) }
                            .buttonStyle(.borderedProminent).disabled(!assistantReady || model.activeJob != nil || !model.jobStarting.isEmpty)
                        Button(T("Open the old draft", "Eski taslağı aç")) { model.openThread(str(s, "thread", "")) }
                    } else {
                        Button(T("Open the task", "Görevi aç")) { model.openThread(str(s, "thread", "")) }.buttonStyle(.borderedProminent)
                    }
                    Button(T("Remove", "Kaldır")) { model.hideSuggestion(s) }
                        .help(T("Takes the card away; the work itself stays on your list.", "Kartı kaldırır; işin kendisi listenizde kalır."))
                } else if s["gone"] as? Bool != true {
                    if s["drafted"] as? Bool == true {
                        // Its task has a draft, however the last run ended: that is where to go on.
                        Button(T("Open the task", "Görevi aç")) { model.openThread(str(s, "thread", "")) }.buttonStyle(.borderedProminent)
                    }
                    Button(status.isEmpty ? T("Start", "Başlat") : T("Start again", "Yeniden başlat")) { model.startJob(s) }
                        .buttonStyle(.borderedProminent).disabled(!assistantReady || model.activeJob != nil || !model.jobStarting.isEmpty)
                    Button(T("Edit", "Düzenle")) { model.editError = ""; model.editingSuggestion = s }
                        .help(T("Choose the form of the draft and which sources it uses.", "Taslağın biçimini ve hangi kaynakları kullanacağını seçin."))
                    Button(T("Later", "Ertele")) { model.snoozeSuggestion(s) }.help(T("Not now: shows again tomorrow.", "Şimdi değil: yarın yeniden gösterir."))
                    Menu {
                        Button(T("Already done", "Zaten yapıldı")) { model.declineSuggestion(s, "done") }
                        Button(T("Not mine", "Bana ait değil")) { model.declineSuggestion(s, "not_mine") }
                        Button(T("Show fewer of this kind", "Bu türü daha az göster")) { model.declineSuggestion(s, "less") }
                    } label: { Text(T("Don't suggest", "Önerme")) } primaryAction: { model.hideSuggestion(s) }
                    .fixedSize().help(T("Stays away until its sources say something new. The work itself is not closed.", "Kaynaklarında yeni bir şey olana kadar önerilmez. İşin kendisi kapanmaz."))
                }
            }.controlSize(.regular)
            Label(T("Draft only · Nothing is sent", "Yalnızca taslak · Gönderim yapılmaz"),systemImage:"lock")
                .font(.caption).foregroundStyle(.secondary)
        }.padding(18).background(Desk.paper,in:RoundedRectangle(cornerRadius:15))
        .overlay(RoundedRectangle(cornerRadius:15).stroke(Desk.rule))
    }
}

/// Edit: the form and length of the draft, a note of the owner's, and sources to leave out. It
/// can only narrow what the assistant reads; it adds no source and sends nothing.
struct SuggestionEditSheet: View {
    @ObservedObject var model: Model
    let s: [String: Any]
    @State private var format = ""
    @State private var length = "short"
    @State private var note = ""
    @State private var leftOut: Set<String> = []
    var sources: [[String: Any]] { s["sources"] as? [[String: Any]] ?? [] }
    var formats: [String] { s["formats"] as? [String] ?? [] }
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(T("Edit the draft", "Taslağı düzenle")).font(.title3.bold())
            Text(suggestionTitle(s)).foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 6) {
                Text(T("Form", "Biçim")).font(.headline)
                Picker("", selection: $format) { ForEach(formats, id: \.self) { Text(draftFormatName($0)).tag($0) } }.labelsHidden().pickerStyle(.radioGroup)
            }
            HStack {
                Text(T("Length", "Uzunluk")).font(.headline)
                Picker("", selection: $length) { Text(T("Short", "Kısa")).tag("short"); Text(T("Medium", "Orta")).tag("medium") }.labelsHidden().pickerStyle(.segmented).fixedSize()
            }
            VStack(alignment: .leading, spacing: 6) {
                Text(T("Sources the draft uses", "Taslağın kullanacağı kaynaklar")).font(.headline)
                ForEach(sources.indices, id: \.self) { i in
                    let ref = str(sources[i], "ref", "")
                    Toggle(suggestionSourceLabel(sources[i]), isOn: Binding(get: { !leftOut.contains(ref) }, set: { if $0 { leftOut.remove(ref) } else { leftOut.insert(ref) } }))
                }
                Text(T("You can leave a source out. No other source can be added here.", "Bir kaynağı dışarıda bırakabilirsiniz. Buradan başka kaynak eklenemez.")).font(.caption).foregroundStyle(.secondary)
            }
            VStack(alignment: .leading, spacing: 6) {
                Text(T("Your note (optional)", "Notunuz (isteğe bağlı)")).font(.headline)
                TextField(T("For example: keep it polite and short", "Örneğin: kibar ve kısa olsun"), text: $note, axis: .vertical).lineLimit(2...3).textFieldStyle(.roundedBorder)
                Text(T("\(note.count)/300 · It shapes the draft only; it sends nothing and opens no other note.", "\(note.count)/300 · Yalnızca taslağı biçimlendirir; bir şey göndermez, başka not açmaz.")).font(.caption).foregroundStyle(note.count > 300 ? .orange : .secondary)
            }
            if !model.editError.isEmpty { Text(jobErrorText(model.editError)).font(.caption).foregroundStyle(.orange) }
            HStack {
                Spacer()
                Button(T("Cancel", "Vazgeç")) { model.editingSuggestion = [:]; model.editError = "" }.keyboardShortcut(.cancelAction)
                Button(T("Save", "Kaydet")) {
                    model.saveSuggestionOptions(s, ["format": format, "length": length, "note": note, "exclude": Array(leftOut).sorted()])
                }.buttonStyle(.borderedProminent).disabled(note.count > 300).keyboardShortcut(.defaultAction)
            }
        }
        .padding(20).frame(width: 520)
        .onAppear {
            let options = s["options"] as? [String: Any] ?? [:]
            format = str(options, "format", formats.first ?? ""); length = str(options, "length", "short")
            note = str(options, "note", ""); leftOut = Set(options["exclude"] as? [String] ?? [])
        }
    }
}

// MARK: - Tasks

func taskStateName(_ key: String) -> (String, Color) {
    switch key {
    case "needs_reply": return (T("Waiting for your answer", "Yanıtınızı bekliyor"), .orange)
    case "empty": return (T("No draft yet", "Henüz taslak yok"), .secondary)
    case "ready": return (T("Ready", "Hazır"), .green)
    default: return jobStateName(key)
    }
}
func taskFilterName(_ key: String) -> String {
    switch key {
    case "running": return T("Running", "Çalışıyor")
    case "needs_reply": return T("Waiting for you", "Yanıt bekliyor")
    case "ready": return T("Ready", "Hazır")
    case "archived": return T("Archive", "Arşiv")
    default: return T("All", "Tümü")
    }
}
/// A task's title as its list and its page show it: what is prepared, for which work.
func taskTitle(_ t: [String: Any]) -> String {
    let card = t["card"] as? [String: Any] ?? [:]
    let made = card.isEmpty ? "" : suggestionTitle(card)
    return made.isEmpty ? str(t, "title", "") : made
}
func clockLabel(_ at: Double) -> String {
    let f = DateFormatter(); f.locale = Lang.locale
    f.setLocalizedDateFormatFromTemplate(Calendar.current.isDateInToday(Date(timeIntervalSince1970: at)) ? "HHmm" : "dMMMHHmm")
    return f.string(from: Date(timeIntervalSince1970: at))
}
/// A reason a message or a version change was refused, in plain words.
func taskErrorText(_ code: String) -> String {
    switch code {
    case "message_empty": return T("Write something first.", "Önce bir şey yazın.")
    case "message_too_long": return T("That is too long for one message. Shorten it and send again.", "Bu, tek mesaj için fazla uzun. Kısaltıp yeniden gönderin.")
    case "thread_no_sources": return T("None of this task's sources is open to it any more, so the assistant has nothing to work from.", "Bu görevin kaynaklarından hiçbiri artık erişilebilir değil; asistanın dayanacağı bir şey kalmadı.")
    case "thread_running": return T("Stop the run first, then archive.", "Önce çalışmayı durdurun, sonra arşivleyin.")
    case "thread_archived": return T("This task is archived. Bring it back to write to it.", "Bu görev arşivde. Yazmak için arşivden çıkarın.")
    case "turn_too_large": return T("This is too much for one turn. Ask for a narrower part.", "Bu, tek tur için fazla büyük. Daha dar bir kısmını isteyin.")
    case "job_another_running": return T("The assistant is busy with another run. Your text is kept; send it when that ends.", "Asistan başka bir çalışmayla meşgul. Yazdığınız duruyor; o bitince gönderin.")
    case "reply_unknown_type", "reply_without_message", "reply_wrong_version": return jobErrorText("reply_unparseable")
    default: return jobErrorText(code)
    }
}

/// Tasks ("Görev ve belge"): the list in the middle, the chosen task on the right with its draft
/// above and the talk below. In a narrow window the list and the task take turns.
// MARK: - Task workspace
private enum Desk {
    static func color(_ light: (CGFloat,CGFloat,CGFloat), _ dark: (CGFloat,CGFloat,CGFloat)) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let rgb = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
            return NSColor(srgbRed: rgb.0, green: rgb.1, blue: rgb.2, alpha: 1)
        })
    }
    static let green = color((0.07,0.38,0.31),(0.52,0.86,0.74))
    static let paper = color((1,0.997,0.982),(0.126,0.14,0.137))
    static let fog = color((0.963,0.966,0.945),(0.105,0.117,0.112))
    static let selected = color((0.88,0.935,0.905),(0.14,0.25,0.215))
    static let rule = Color.primary.opacity(0.105)
    static func symbol(_ kind: String) -> String {
        switch kind {
        case "follow_up": return "envelope"
        case "decision_compare": return "arrow.left.arrow.right"
        case "risk_review": return "flag"
        case "commitment": return "checklist"
        default: return "doc.text"
        }
    }
}

struct TasksView: View {
    @ObservedObject var model: Model
    private var idea: [String: Any]? { model.pendingIdeas.first { str($0, "id", "") == model.selectedIdea } }
    private var selected: Bool { !model.selectedThread.isEmpty || idea != nil }
    var body: some View {
        GeometryReader { geo in
            let wide = geo.size.width >= 744
            HStack(spacing: 0) {
                if wide || !selected {
                    TaskRail(model: model).frame(width: wide ? min(286, max(232, geo.size.width * 0.27)) : geo.size.width)
                    if wide { Divider() }
                }
                if wide || selected {
                    Group {
                        if let idea {
                            ScrollView {
                                VStack(alignment: .leading, spacing: 19) {
                                    if !wide {
                                        Button { model.previewIdea("") } label: { Label(T("Tasks", "Görevler"), systemImage: "chevron.left") }.buttonStyle(.link)
                                    }
                                    Label(T("Suggested for today","Bugünün önerisi"), systemImage: "sparkles").foregroundStyle(Desk.green).font(.headline)
                                    SuggestionCard(model: model, s: idea)
                                }.padding(24)
                            }
                            .sheet(isPresented: Binding(get: { !model.editingSuggestion.isEmpty }, set: { if !$0 { model.editingSuggestion = [:]; model.editError = "" } })) {
                                SuggestionEditSheet(model: model, s: model.editingSuggestion)
                            }
                        } else if !model.selectedThread.isEmpty {
                            TaskDetail(model: model, wide: wide && geo.size.height >= 600)
                        } else if model.threadRows.isEmpty && model.threadQuery.isEmpty && model.threadFilter == "all" && !model.work.isEmpty {
                            ScrollView {
                                VStack(alignment: .leading, spacing: 20) {
                                    Text(T("Today", "Bugün")).font(.system(size: 28, weight: .medium, design: .serif))
                                    WorkList(model: model)
                                }.padding(24)
                            }
                        } else {
                            VStack(spacing: 15) {
                                Image(systemName: "doc.text.magnifyingglass").font(.system(size: 28)).foregroundStyle(Desk.green)
                                    .frame(width: 62, height: 62).background(Desk.selected, in: Circle())
                                Text(T("Your workspace", "Çalışma alanın")).font(.system(size: 29, design: .serif))
                                Text(T("Choose a task to view the draft, sources and conversation.", "Taslağı, kaynakları ve sohbeti görmek için bir görev seç."))
                                    .foregroundStyle(.secondary).multilineTextAlignment(.center).frame(maxWidth: 330)
                                Button(T("View today's work", "Bugünün işlerine bak")) { model.page = "Overview" }.controlSize(.large)
                            }.padding()
                        }
                    }.frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
            .background(Desk.paper)
            .onChange(of: model.threadRows.compactMap { $0["id"] as? String } + model.pendingIdeas.compactMap { $0["id"] as? String }, initial: true) {
                guard wide, !selected, model.threadQuery.isEmpty, model.threadFilter == "all" else { return }
                if let first = model.threadRows.first {
                    model.selectedThread = str(first, "id", "")
                    model.loadThread(markRead: false)
                } else if let first = model.pendingIdeas.first { model.previewIdea(str(first, "id", "")) }
            }
        }
        .tint(Desk.green)
        .onAppear { model.loadThreads(); model.loadSuggestions(); model.loadThread(markRead: false) }
    }
}

private struct DeskItem: Identifiable {
    let data: [String: Any]
    var id: String { str(data, "id", "") }
}

struct TaskRail: View {
    @ObservedObject var model: Model
    let filters = ["all", "running", "needs_reply", "ready", "archived"]
    var ideas: [[String: Any]] {
        guard model.threadFilter == "all" else { return [] }
        return model.pendingIdeas.filter { model.threadQuery.isEmpty || (suggestionTitle($0) + " " + str($0,"project","")).localizedCaseInsensitiveContains(model.threadQuery) }
    }
    func section(_ title: String) -> some View {
        Text(title.uppercased()).font(.system(size: 10, weight: .semibold)).kerning(1.2).foregroundStyle(.secondary).padding(.horizontal,12).padding(.top,15).padding(.bottom,4)
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(T("Tasks", "Görevler")).font(.system(size: 20,weight: .semibold))
                Spacer()
                Menu {
                    Picker("", selection: $model.threadFilter) { ForEach(filters, id: \.self) { Text(taskFilterName($0)).tag($0) } }
                } label: { Image(systemName: "line.3.horizontal.decrease.circle").font(.title3) }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().accessibilityLabel(T("Filter tasks","Görevleri filtrele"))
            }.padding(.horizontal,8)
            HStack(spacing: 7) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField(T("Search tasks", "Görevlerde ara"), text: $model.threadQuery).textFieldStyle(.plain)
                if !model.threadQuery.isEmpty {
                    Button { model.threadQuery = "" } label: { Image(systemName:"xmark.circle.fill") }.buttonStyle(.plain).accessibilityLabel(T("Clear","Temizle"))
                }
            }.padding(9).background(Color.secondary.opacity(0.085),in: RoundedRectangle(cornerRadius: 9)).padding(.horizontal,4)
            if model.threadFilter != "all" {
                Button { model.threadFilter = "all" } label: { Label(taskFilterName(model.threadFilter), systemImage:"xmark.circle") }.buttonStyle(.link).padding(.horizontal,8)
            }
            ScrollView {
                LazyVStack(alignment:.leading,spacing: 5) {
                    if !ideas.isEmpty {
                        section(T("Suggested", "Önerilenler"))
                        ForEach(ideas.map(DeskItem.init)) { item in TaskRow(model: model, t: item.data, idea: true) }
                    }
                    if !model.threadRows.isEmpty {
                        section(T("My tasks", "Görevlerim"))
                        ForEach(model.threadRows.map(DeskItem.init)) { item in TaskRow(model: model, t: item.data) }
                    } else if ideas.isEmpty {
                        Text(T("No matching tasks", "Görev bulunamadı")).foregroundStyle(.secondary).padding()
                        Button(T("View today's work","Bugünün işlerine bak")) { model.page = "Overview" }.buttonStyle(.link).padding(.horizontal)
                    }
                    if let total = model.threads["total"] as? Int, total > model.threadRows.count {
                        Text(T("Search to find older tasks.", "Eski görevler için arama yapın.")).font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
        }
        .padding(.horizontal, 11).padding(.top, 20).background(Desk.fog)
        .onChange(of: model.threadFilter) { _, _ in model.loadThreads() }
        .onChange(of: model.threadQuery) { _, _ in model.loadThreads() }
    }
}

struct TaskRow: View {
    @ObservedObject var model: Model
    let t: [String: Any]
    var idea = false
    var rowID: String { str(t,"id","") }
    var chosen: Bool { rowID == (idea ? model.selectedIdea : model.selectedThread) }
    var title: String { idea ? suggestionTitle(t) : taskTitle(t) }
    var body: some View {
        let state = taskStateName(str(t, "state", ""))
        let project = str(t, "project", "")
        Button {
            if idea { model.previewIdea(rowID) } else { model.openThread(rowID) }
        } label: {
            VStack(alignment:.leading,spacing:7) {
                HStack(spacing:6) {
                    Image(systemName: idea ? "sparkles" : Desk.symbol(str(t,"kind",""))).foregroundStyle(Desk.green)
                    Text(project.isEmpty ? (idea ? T("Suggestion","Öneri") : T("Task","Görev")) : project).lineLimit(1)
                    Spacer(minLength:0)
                    if !idea { Text(ago(num(t,"last_at"))).lineLimit(1) }
                }.font(.caption).foregroundStyle(.secondary)
                Text(title).font(.system(size:14,weight:.medium)).multilineTextAlignment(.leading).lineLimit(3).fixedSize(horizontal:false,vertical:true)
                if !idea {
                    HStack(spacing:6) {
                        if ["running","queued"].contains(str(t,"state","")) { ProgressView().controlSize(.mini) }
                        else { Circle().fill(state.1).frame(width:6,height:6) }
                        Text(state.0).font(.caption)
                        Spacer()
                        if t["unread"] as? Bool == true && !chosen { Image(systemName:"envelope.badge").foregroundStyle(Desk.green).accessibilityLabel(T("Unread","Okunmadı")) }
                    }
                }
            }.padding(13).frame(maxWidth:.infinity,alignment:.leading)
             .background(chosen ? Desk.selected : Desk.paper,in:RoundedRectangle(cornerRadius:12))
             .overlay(RoundedRectangle(cornerRadius:12).stroke(chosen ? Desk.green : Desk.rule))
             .contentShape(Rectangle())
        }.buttonStyle(.plain).help(title)
    }
}

struct TaskDetail: View {
    @ObservedObject var model: Model
    let wide: Bool
    @State private var tab = "document"
    @State private var share: CGFloat = 0.5      // of the height, for the draft; the rest is the talk
    @State private var dragFrom: CGFloat?
    var t: [String: Any] { model.thread }
    var versions: [[String: Any]] { t["versions"] as? [[String: Any]] ?? [] }
    var body: some View {
        if t.isEmpty {
            ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            HStack(alignment: .top, spacing: 0) {
            VStack(alignment: .leading, spacing: 0) {
                header.padding(.horizontal, 24).padding(.top, 20).padding(.bottom, 16)
                Divider()
                if versions.isEmpty {
                    TaskTalk(model: model)
                } else if wide {
                    // The draft above, the talk below, the line between them dragged by the owner.
                    GeometryReader { area in
                        let top = max(120, min(area.size.height - 236, area.size.height * share))
                        VStack(spacing: 0) {
                            TaskDocument(model: model).frame(height: top)
                            Capsule().fill(Color.secondary.opacity(0.35)).frame(width:42,height:4).frame(maxWidth:.infinity).padding(.vertical,4).contentShape(Rectangle())
                                .onHover { inside in if inside { NSCursor.resizeUpDown.push() } else { NSCursor.pop() } }
                                .gesture(DragGesture().onChanged { drag in
                                    let from = dragFrom ?? top
                                    dragFrom = from
                                    share = min(0.82, max(0.18, (from + drag.translation.height) / max(area.size.height, 1)))
                                }.onEnded { _ in dragFrom = nil })
                                .accessibilityLabel(T("Divider between the draft and the talk", "Belge ile sohbet arasındaki ayırıcı"))
                            TaskTalk(model: model).frame(maxHeight: .infinity)
                        }
                    }
                } else {
                    Picker("", selection: $tab) { Text(T("Draft", "Belge")).tag("document"); Text(T("Talk", "Sohbet")).tag("talk") }
                        .pickerStyle(.segmented).labelsHidden().padding(.horizontal, 22).padding(.vertical, 8)
                    // Both stay alive, so what was typed and where each was scrolled survive the switch.
                    ZStack {
                        TaskDocument(model: model).opacity(tab == "document" ? 1 : 0).allowsHitTesting(tab == "document")
                        TaskTalk(model: model).opacity(tab == "talk" ? 1 : 0).allowsHitTesting(tab == "talk")
                    }
                }
            }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
            .sheet(isPresented: $model.showSources) {
                VStack(alignment: .leading,spacing: 0) {
                    HStack {
                        Label(T("Sources and history","Kaynaklar ve geçmiş"),systemImage:"books.vertical").font(.headline)
                        Spacer()
                        Button(T("Done","Kapat")) { model.showSources = false }.keyboardShortcut(.cancelAction)
                    }.padding(18)
                    Divider()
                    TaskSources(model:model)
                }.frame(width: 480,height: 480).background(Desk.paper)
            }
        }
    }
    var header: some View {
        let state = taskStateName(str(t, "state", ""))
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                if !wide {
                    Button { model.selectedThread = ""; model.thread = [:] } label: { Label(T("Tasks", "Görevler"), systemImage: "chevron.left") }.buttonStyle(.link)
                }
                Text(str(t, "project", "")).font(.caption.weight(.semibold)).textCase(.uppercase).kerning(1).foregroundStyle(.secondary)
                HStack(spacing: 5) {
                    if model.threadActive { ProgressView().controlSize(.mini) }
                    Text("· " + state.0).font(.caption.weight(.medium)).foregroundStyle(state.1)
                }.accessibilityElement(children: .combine)
                Spacer()
                if model.threadActive { Button(T("Stop", "Durdur")) { model.stopThread() }.keyboardShortcut(".", modifiers: .command) }
                Button { model.showSources.toggle() } label: { Label(T("Sources", "Kaynaklar"), systemImage: "books.vertical") }
                    .help(T("The passages this task rests on, and what happened when.", "Bu görevin dayandığı pasajlar ve neyin ne zaman olduğu."))
                Menu {
                    if t["archived"] as? Bool == true { Button(T("Bring back from the archive", "Arşivden çıkar")) { model.archiveThread(false) } }
                    else { Button(T("Archive", "Arşivle")) { model.archiveThread(true) }.disabled(model.threadActive) }
                } label: { Image(systemName: "ellipsis.circle") }.menuStyle(.borderlessButton).fixedSize()
                    .help(T("Archiving hides the task. It does not close the work it is about.", "Arşivlemek görevi gizler. Asıl işi kapatmaz."))
            }.controlSize(.small)
            Text(taskTitle(t)).font(.system(size: 28, design: .serif)).lineLimit(2).help(taskTitle(t))
            let why = suggestionWhy(t["card"] as? [String: Any] ?? [:])
            if !why.isEmpty { Text(why).font(.callout).foregroundStyle(.secondary).lineLimit(2).help(why) }
        }
    }
}

/// The draft: one version at a time, never changed in place. A change is a new version; an old
/// one can be looked at, compared and restored.
struct TaskDocument: View {
    @ObservedObject var model: Model
    @State private var editing = false
    @State private var edited = ""
    @State private var copied = false
    var t: [String: Any] { model.thread }
    var id: String { str(t, "id", "") }
    var versions: [[String: Any]] { t["versions"] as? [[String: Any]] ?? [] }
    var active: Int { Int(num(t, "active_version")) }
    var shown: Int { model.shownVersion(t) }
    var version: [String: Any] { versions.first { Int(num($0, "number")) == shown } ?? versions.last ?? [:] }
    var comparing: Bool { !model.comparison.isEmpty && Int(num(model.comparison, "newer")) == shown }
    func name(_ v: [String: Any]) -> String {
        let n = Int(num(v, "number"))
        var label = "v\(n)"
        switch str(v, "origin", "") {
        case "restore": label += T(" · restored from v\(Int(num(v, "parent")))", " · v\(Int(num(v, "parent"))) geri yüklendi")
        case "owner": label += T(" · your edit", " · sizin düzenlemeniz")
        default: break
        }
        return n == active ? label + T(" · current", " · güncel") : label
    }
    var difference: AttributedString {
        var out = AttributedString()
        for part in model.comparison["parts"] as? [[String: Any]] ?? [] {
            var piece = AttributedString(str(part, "text", ""))
            switch str(part, "op", "") {
            case "removed": piece.strikethroughStyle = .single; piece.foregroundColor = .red
            case "added": piece.backgroundColor = Color.green.opacity(0.25)
            default: break
            }
            out += piece
        }
        return out
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Picker(T("Version", "Sürüm"), selection: Binding(get: { shown }, set: { model.pickedVersion[id] = $0 == active ? nil : $0; model.comparison = [:]; editing = false })) {
                    ForEach(versions.indices, id: \.self) { i in Text(name(versions[i])).tag(Int(num(versions[i], "number"))) }
                }.labelsHidden().frame(maxWidth: 146).disabled(editing).accessibilityLabel(T("Version", "Sürüm"))
                if versions.count > 1 && !editing {
                    Menu(comparing ? T("Comparing with v\(Int(num(model.comparison, "older")))", "v\(Int(num(model.comparison, "older"))) ile karşılaştırılıyor") : T("Compare", "Karşılaştır")) {
                        ForEach(versions.indices, id: \.self) { i in
                            let n = Int(num(versions[i], "number"))
                            if n != shown { Button(T("with v\(n)", "v\(n) ile")) { model.compareVersions(n, shown) } }
                        }
                        if comparing { Divider(); Button(T("Stop comparing", "Karşılaştırmayı kapat")) { model.comparison = [:] } }
                    }.fixedSize()
                }
                if shown != active && !editing {
                    Button(T("Restore", "Geri yükle")) { model.restoreVersion(shown) }
                        .help(T("Makes this draft the current one again as a new version. Nothing is deleted.", "Bu taslağı yeni bir sürüm olarak yeniden güncel yapar. Hiçbir şey silinmez."))
                }
                Spacer()
                Image(systemName: "lock").foregroundStyle(.secondary).accessibilityLabel(T("Not sent", "Gönderilmedi"))
                    .help(T("Carry prepares the draft here. It sends nothing, writes to no card and closes no work.", "Carry taslağı burada hazırlar. Hiçbir şey göndermez, karta yazmaz, işi kapatmaz."))
                if editing {
                    Button(T("Cancel", "Vazgeç")) { editing = false }
                    Button(T("Save version", "Sürümü kaydet")) { model.saveVersion(edited, from: shown) { editing = false } }.buttonStyle(.borderedProminent)
                } else {
                    Button(T("Edit", "Düzenle")) { edited = str(version, "text", ""); editing = true; model.comparison = [:] }
                    Button(copied ? T("Copied", "Kopyalandı") : T("Copy", "Kopyala")) {
                        NSPasteboard.general.clearContents(); NSPasteboard.general.setString(str(version, "text", ""), forType: .string); copied = true
                    }
                }
            }.controlSize(.small)
            if editing {
                TextEditor(text: $edited).font(.body).padding(6).background(Color.secondary.opacity(0.06)).clipShape(RoundedRectangle(cornerRadius: 8))
                    .accessibilityLabel(T("Draft text", "Taslak metni"))
            } else {
                ScrollView {
                    Group {
                        if comparing { Text(difference) } else { Text(str(version, "text", "")) }
                    }.font(.system(size:15)).textSelection(.enabled).lineSpacing(5).frame(maxWidth: .infinity, alignment: .leading).padding(20)
                }.background(Desk.paper,in:RoundedRectangle(cornerRadius:14))
                .overlay(RoundedRectangle(cornerRadius:14).stroke(Desk.rule))
            }
        }
        .padding(.horizontal, 22).padding(.vertical, 14).background(Desk.fog)
        .onChange(of: id) { _, _ in editing = false; copied = false }
        .onChange(of: shown) { _, _ in copied = false }
    }
}

/// The talk with the assistant about this task, and the box the owner writes in. Only what was
/// recorded is shown: messages, versions and how a run ended, nothing made up while it works.
struct TaskTalk: View {
    @ObservedObject var model: Model
    @FocusState private var writing: Bool
    var t: [String: Any] { model.thread }
    var id: String { str(t, "id", "") }
    var messages: [[String: Any]] { t["messages"] as? [[String: Any]] ?? [] }
    var versions: [[String: Any]] { t["versions"] as? [[String: Any]] ?? [] }
    var run: [String: Any] { t["run"] as? [String: Any] ?? [:] }
    var text: Binding<String> { Binding(get: { model.drafts[id] ?? "" }, set: { model.drafts[id] = $0 }) }
    var canSend: Bool { !(model.drafts[id] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && model.sending.isEmpty && !model.threadActive }
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    if t["more"] as? Bool == true {
                        Button(T("Earlier messages", "Daha eski mesajlar")) { model.talkLimit += 50; model.loadThread() }.buttonStyle(.link).frame(maxWidth: .infinity)
                    }
                    ForEach(messages.indices, id: \.self) { i in TaskMessage(model: model, m: messages[i]) }
                    status
                }.padding(.horizontal, 22).padding(.vertical, 12).frame(maxWidth: .infinity, alignment: .leading)
            }
            .defaultScrollAnchor(.bottom)   // stays at the newest message, unless the owner scrolled up to read
            composer.padding(.horizontal, 20).padding(.top, 6).padding(.bottom,16)
        }
    }
    @ViewBuilder var status: some View {
        let state = str(t, "state", "")
        if model.threadActive {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text(state == "queued" ? T("Queued", "Sırada") : T("The assistant is working", "Asistan çalışıyor")).foregroundStyle(.secondary)
                if let started = run["started_at"] as? Double { Text(T("since ", "başlangıç ") + clockLabel(started)).font(.caption).foregroundStyle(.secondary) }
                Button(T("Stop", "Durdur")) { model.stopThread() }.controlSize(.small)
            }
        } else if ["failed", "interrupted", "stopped"].contains(state) {
            VStack(alignment: .leading, spacing: 6) {
                Text(state == "stopped" ? T("You stopped this run. Nothing was changed.", "Bu çalışmayı durdurdunuz. Hiçbir şey değişmedi.") : taskErrorText(str(run, "error", "")))
                    .font(.callout).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                if let last = messages.last(where: { str($0, "sender", "") == "owner" }), versions.isEmpty == false {
                    Button(T("Put my last message back to try again", "Yeniden denemek için son mesajımı geri getir")) { model.drafts[id] = str(last, "text", ""); writing = true }.buttonStyle(.link)
                } else if versions.isEmpty, let card = t["card"] as? [String: Any], !card.isEmpty {
                    Button(T("Start again", "Yeniden başlat")) { model.startJob(card) }.controlSize(.small)
                }
            }
        }
        if t["sources_changed"] as? Bool == true {
            HStack {
                Text(T("The sources of this task changed since they were read.", "Bu görevin kaynakları okunduktan sonra değişti.")).font(.callout).foregroundStyle(.orange)
                Button(T("Check again", "Yeniden kontrol et")) { model.recheckSources() }.controlSize(.small).disabled(model.threadActive)
            }
        } else if t["sources_gone"] as? Bool == true {
            Text(T("Your notes no longer ask for this task. Its drafts stay here.", "Notlarınız artık bu görevi gerektirmiyor. Taslakları burada kalır.")).font(.callout).foregroundStyle(.secondary)
        }
    }
    var composer: some View {
        VStack(alignment: .leading, spacing: 6) {
            if !versions.isEmpty {
                let shown = model.shownVersion(t), active = Int(num(t, "active_version"))
                HStack(spacing: 6) {
                    Label("v\(shown)",systemImage:"doc.text").font(.caption.weight(.medium))
                        .foregroundStyle(shown == active ? Desk.green : Color.orange)
                        .help(T("The assistant will use v\(shown)", "Asistan v\(shown) üzerinde çalışacak"))
                    Spacer(minLength: 2)
                    ForEach([(T("Shorten", "Kısalt"), T("Make it shorter.", "Daha kısa yaz.")),
                             (T("More formal", "Daha resmi yaz"), T("Make it more formal.", "Daha resmi yaz.")),
                             (T("Explain the sources", "Kaynakları açıkla"), T("Which sources is this draft based on, and what does each say?", "Bu taslak hangi kaynaklara dayanıyor, her biri ne diyor?"))], id: \.0) { chip in
                        Button {
                            let prior = model.drafts[id] ?? ""
                            model.drafts[id] = prior.isEmpty ? chip.1 : prior + " " + chip.1
                            writing = true
                        } label: {
                            Text(chip.0).font(.caption).padding(.horizontal,9).padding(.vertical,5).background(Desk.fog,in:Capsule()).overlay(Capsule().stroke(Desk.rule))
                        }.buttonStyle(.plain)
                            .help(T("Puts this into the box; change it before you send.", "Bunu kutuya getirir; göndermeden önce değiştirebilirsiniz."))
                    }
                }
            }
            HStack(alignment: .bottom, spacing: 8) {
                TextField(T("Ask about this task or request a change…", "Görevi sor veya bir değişiklik iste…"), text: text, axis: .vertical)
                    .lineLimit(1...4).textFieldStyle(.plain).font(.system(size:14)).padding(.vertical,5).focused($writing)
                    .onSubmit { if canSend { model.sendMessage() } }
                    .onKeyPress(keys: [.return]) { press in
                        guard press.modifiers.contains(.shift) else { return .ignored }   // Return sends; Shift+Return is a new line
                        model.drafts[id] = (model.drafts[id] ?? "") + "\n"
                        return .handled
                    }
                    .accessibilityLabel(T("Message to the assistant", "Asistana mesaj"))
                Button { model.sendMessage() } label: { Image(systemName: "arrow.up.circle.fill").font(.system(size:30)) }
                    .buttonStyle(.plain).foregroundStyle(canSend ? Desk.green : Color.secondary.opacity(0.45)).disabled(!canSend)
                    .help(T("Send (Return)", "Gönder (Return)")).accessibilityLabel(T("Send", "Gönder"))
            }.padding(.leading,14).padding(.trailing,9).padding(.vertical,10)
             .background(Desk.paper,in:RoundedRectangle(cornerRadius:16))
             .overlay(RoundedRectangle(cornerRadius:16).stroke(writing ? Desk.green : Color.secondary.opacity(0.32)))
             .shadow(color:Color.black.opacity(0.045),radius:6,y:2)
            if let refused = model.sendErrors[id] {
                Text(taskErrorText(refused)).font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            } else if model.threadActive && !(model.drafts[id] ?? "").isEmpty {
                Text(T("Kept here; send it when the assistant is done. It is not sent by itself.", "Burada duruyor; asistan bitirince gönderin. Kendiliğinden gönderilmez.")).font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

struct TaskMessage: View {
    @ObservedObject var model: Model
    let m: [String: Any]
    var refs: [String] { m["refs"] as? [String] ?? [] }
    var body: some View {
        let sender = str(m, "sender", ""), type = str(m, "type", ""), id = str(model.thread, "id", "")
        if sender == "carry" {
            Text(note(type)).font(.caption).foregroundStyle(.secondary).frame(maxWidth: .infinity)
        } else if sender == "owner" {
            HStack { Spacer(minLength: 60); bubble(Desk.selected, trailing: true) { Text(str(m, "text", "")).textSelection(.enabled) } }
        } else {
            HStack {
                bubble(Desk.fog, trailing: false) {
                    VStack(alignment: .leading, spacing: 6) {
                        if let n = m["version"] as? Int {
                            Button { model.pickedVersion[id] = n == Int(num(model.thread, "active_version")) ? nil : n; model.comparison = [:] } label: {
                                Label(T("Draft v\(n) is ready", "Taslak v\(n) hazır"), systemImage: "doc.text").font(.callout.weight(.semibold))
                            }.buttonStyle(.link)
                        }
                        if !str(m, "text", "").isEmpty { Text(str(m, "text", "")).textSelection(.enabled).fixedSize(horizontal: false, vertical: true) }
                        if type == "question" {
                            FlowLayout(spacing: 6) {
                                ForEach(m["options"] as? [String] ?? [], id: \.self) { option in
                                    Button(option) { model.drafts[id] = option }.controlSize(.small)
                                }
                            }
                        }
                        if !refs.isEmpty {
                            FlowLayout(spacing: 5) {
                                ForEach(refs, id: \.self) { ref in
                                    Button { model.showSources = true } label: {
                                        Text(sourceName(ref)).font(.caption).lineLimit(1).padding(.horizontal, 7).padding(.vertical, 2).background(Color.secondary.opacity(0.14)).clipShape(Capsule())
                                    }.buttonStyle(.plain).help(T("Show this source", "Bu kaynağı göster"))
                                }
                            }
                        }
                    }
                }
                Spacer(minLength: 60)
            }
        }
    }
    /// A ref means what it meant when the message was written: it is looked up in that snapshot.
    func sourceName(_ ref: String) -> String {
        let snaps = model.thread["snapshots"] as? [[String: Any]] ?? []
        let snap = snaps.first { Int(num($0, "id")) == Int(num(m, "snapshot")) } ?? snaps.last ?? [:]
        let source = (snap["sources"] as? [[String: Any]] ?? []).first { str($0, "ref", "") == ref }
        return source.map { ref + " · " + suggestionSourceLabel($0) } ?? ref
    }
    func note(_ type: String) -> String {
        let n = Int(num(m, "version")), from = (m["options"] as? [String] ?? []).first ?? ""
        switch type {
        case "restored": return T("You restored v\(from); it is now v\(n).", "v\(from) sürümünü geri yüklediniz; artık v\(n).") + "  " + clockLabel(num(m, "at"))
        case "edited": return T("Your edit of v\(from) was saved as v\(n).", "v\(from) üzerindeki düzenlemeniz v\(n) olarak kaydedildi.") + "  " + clockLabel(num(m, "at"))
        case "sources_updated": return T("The sources were read again.", "Kaynaklar yeniden okundu.") + "  " + clockLabel(num(m, "at"))
        default: return clockLabel(num(m, "at"))
        }
    }
    func bubble<Content: View>(_ color: Color, trailing: Bool, @ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: trailing ? .trailing : .leading, spacing: 3) {
            content().padding(.horizontal, 12).padding(.vertical, 8).background(color).clipShape(RoundedRectangle(cornerRadius: 12))
            Text(clockLabel(num(m, "at"))).font(.caption2).foregroundStyle(.secondary)
        }
    }
}

/// Opened when asked for: the passages this task rests on, under the refs they had, and what
/// happened when. Not a fourth column.
struct TaskSources: View {
    @ObservedObject var model: Model
    var snapshots: [[String: Any]] { model.thread["snapshots"] as? [[String: Any]] ?? [] }
    var timeline: [[String: Any]] { model.thread["timeline"] as? [[String: Any]] ?? [] }
    func field(_ key: String) -> String {
        switch key {
        case "next_action": return T("Next step", "Sıradaki adım")
        case "waiting_on": return T("Waiting for", "Beklenen")
        case "review_by": return T("Review day", "Gözden geçirme tarihi")
        case "due_day": return T("Due", "Teslim")
        case "open_check": return T("Open box", "Açık madde")
        default: return key
        }
    }
    func event(_ e: [String: Any]) -> String {
        let n = Int(num(e, "version"))
        switch str(e, "kind", "") {
        case "queued": return T("Queued", "Sıraya alındı")
        case "running": return T("Run started", "Çalışma başladı")
        case "assistant_started": return T("Assistant started", "Asistan başlatıldı")
        case "ready": return T("Run finished", "Çalışma bitti")
        case "failed": return T("Run failed", "Çalışma başarısız oldu")
        case "stopped": return T("Stopped by you", "Siz durdurdunuz")
        case "interrupted": return T("Run was cut off", "Çalışma kesildi")
        case "version_run": return T("v\(n) made by the assistant", "v\(n) asistan tarafından hazırlandı")
        case "version_restore": return T("v\(n) restored from v\(Int(num(e, "parent")))", "v\(n), v\(Int(num(e, "parent"))) sürümünden geri yüklendi")
        case "version_owner": return T("v\(n) saved from your edit", "v\(n) düzenlemenizden kaydedildi")
        default: return str(e, "kind", "")
        }
    }
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Text(T("Sources", "Kaynaklar")).font(.headline)
                if let current = snapshots.last {
                    let sources = current["sources"] as? [[String: Any]] ?? []
                    ForEach(sources.indices, id: \.self) { i in
                        let src = sources[i], open = src["available"] as? Bool != false
                        VStack(alignment: .leading, spacing: 5) {
                            Button { openWork(model, src) } label: {
                                Text(str(src, "ref", "") + " · " + suggestionSourceLabel(src)).font(.callout.weight(.semibold)).multilineTextAlignment(.leading)
                            }.buttonStyle(.plain).help(T("Open", "Aç"))
                            if !open { Text(T("No longer open to this task; it is not sent to the assistant.", "Artık bu göreve açık değil; asistana gönderilmez.")).font(.caption).foregroundStyle(.orange) }
                            ForEach((src["passages"] as? [[String: Any]] ?? []).indices, id: \.self) { j in
                                let p = (src["passages"] as? [[String: Any]] ?? [])[j]
                                VStack(alignment: .leading, spacing: 2) {
                                    if !str(p, "field", "").isEmpty { Text(field(str(p, "field", ""))).font(.caption2).foregroundStyle(.secondary) }
                                    Text(str(p, "text", "")).font(.callout).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                                    if !str(p, "quote", "").isEmpty && str(p, "quote", "") != str(p, "text", "") {
                                        Text("“" + str(p, "quote", "") + "”").font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                                    }
                                }.padding(8).frame(maxWidth: .infinity, alignment: .leading).background(Color.secondary.opacity(0.07)).clipShape(RoundedRectangle(cornerRadius: 8)).opacity(open ? 1 : 0.5)
                            }
                        }
                    }
                    if snapshots.count > 1 {
                        Text(T("The sources were read \(snapshots.count) times; an earlier answer keeps the sources it was given.", "Kaynaklar \(snapshots.count) kez okundu; önceki bir yanıt, o zaman verilen kaynaklarını korur.")).font(.caption).foregroundStyle(.secondary)
                    }
                }
                Divider()
                Text(T("History", "Geçmiş")).font(.headline)
                ForEach(timeline.indices, id: \.self) { i in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(clockLabel(num(timeline[i], "at"))).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        Text(event(timeline[i])).font(.callout)
                    }
                }
            }.padding(14).frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// Settings › General: whether the owner's assistant may read short passages to propose more,
/// with what is sent and what it costs said plainly, and a way to forget what was turned down.
struct SuggestionSettings: View {
    @ObservedObject var model: Model
    var less: [String: Any] { model.suggestionSettings["less"] as? [String: Any] ?? [:] }
    var body: some View {
        GroupBox(T("Suggestions on Home", "Ana sayfadaki öneriler")) {
            VStack(alignment: .leading, spacing: 10) {
                Text(T("Carry finds work it can prepare from your own notes with rules that run on this Mac: accepted meeting and chat items, your project notes and the Trello cards you chose. Nothing leaves this Mac for that.",
                       "Carry, hazırlayabileceği işleri kendi notlarınızdan, bu Mac'te çalışan kurallarla bulur: kabul ettiğiniz toplantı ve sohbet maddeleri, proje notlarınız ve seçtiğiniz Trello kartları. Bunun için bu Mac'ten hiçbir şey çıkmaz.")).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Toggle(T("Let my assistant read changed projects and propose more", "Asistanım değişen projelerimi okuyup ek öneri çıkarsın"),
                       isOn: Binding(get: { model.modelDiscovery }, set: { model.setModelDiscovery($0) }))
                Text(T("When on: for a project whose notes changed, up to 12 short passages (items you accepted and the project note's next step, wait and review day) go to your own Claude Code, once for each change. Only your own notes folder, never your team's; no tools, nothing is written or sent. Each reading is one short request on your Claude subscription. When off, no passage is sent and the rules keep working.",
                       "Açıkken: notları değişen bir proje için en fazla 12 kısa pasaj (kabul ettiğiniz maddeler ve proje notunun sıradaki adımı, beklediği şey ve gözden geçirme tarihi) kendi Claude Code'unuza gider; her değişiklik için bir kez. Yalnızca kendi not klasörünüz, ekibinizinki asla; araç yok, bir şey yazılmaz ya da gönderilmez. Her okuma, Claude aboneliğinizden kısa bir istek harcar. Kapalıyken hiçbir pasaj gönderilmez ve kurallar çalışmaya devam eder.")).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Divider()
                if !less.isEmpty {
                    Text(T("You asked for fewer: ", "Daha az göster dedikleriniz: ") + less.keys.sorted().map { "\(suggestionKindName($0)) (\(Int(num(less, $0))))" }.joined(separator: ", ")).font(.caption)
                }
                HStack {
                    Button(T("Reset suggestion preferences", "Öneri tercihlerini sıfırla")) { model.resetSuggestionPreferences() }
                    Text(T("Brings back what you turned down or snoozed. Only the reason and the kind were kept, never the text.", "Önermeyin dediklerinizi ve ertelediklerinizi geri getirir. Yalnızca neden ve tür saklanmıştı, metin asla.")).font(.caption).foregroundStyle(.secondary)
                }
            }.padding(12).frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// İşleriniz: one row per piece of work, its sources as badges; dated work first.
struct WorkList: View {
    @ObservedObject var model: Model
    @State private var all = false
    @State private var showOwned = false
    @State private var showDecisions = false
    static let first = 12
    var rows: [[String: Any]] { model.work["items"] as? [[String: Any]] ?? [] }
    var owned: [[String: Any]] { model.work["owned"] as? [[String: Any]] ?? [] }
    var decisions: [[String: Any]] { model.work["decisions"] as? [[String: Any]] ?? [] }
    var trello: [String: Any] { model.work["trello"] as? [String: Any] ?? [:] }
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if !model.signedIn && model.teamConnected {
                HStack(spacing: 12) {
                    Image(systemName: "person.crop.circle").font(.title2).foregroundStyle(Color.accentColor)
                    Text(T("Sign in with your company mail to see your Trello cards and the team notes waiting for you here.",
                           "Trello kartlarınızı ve sizi bekleyen ekip notlarını burada görmek için şirket mailinizle giriş yapın.")).fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    Button(T("Sign in", "Giriş yap")) { model.signIn() }.buttonStyle(.borderedProminent)
                }.padding(12).background(Color.accentColor.opacity(0.07)).clipShape(RoundedRectangle(cornerRadius: 10))
            } else if model.signedIn && trello["connected"] as? Bool != true && !model.work.isEmpty {
                let revoked = str(trello, "error", "") == "trello_unauthorized"
                HStack {
                    Text(revoked ? UIError("trello_unauthorized").localizedDescription
                                 : T("Trello is not connected, so your cards are not here yet.", "Trello bağlı değil; kartlarınız bu yüzden burada değil."))
                        .foregroundStyle(revoked ? .orange : .secondary)
                    Spacer()
                    Button(T("Connect Trello", "Trello'yu bağla")) { model.signIn(step: 1) }
                }
            }
            if let error = trello["error"] as? String, !error.isEmpty, error != "trello_unauthorized" {
                Text(T("Trello could not be reached; these are the cards seen last.", "Trello'ya ulaşılamadı; bunlar son görülen kartlar.")).font(.caption).foregroundStyle(.orange)
            }
            if model.work.isEmpty {
                ProgressView().controlSize(.small)
            } else if rows.isEmpty {
                Text(T("Nothing waits for you. Your Trello cards and the work you accept in Review show up here.",
                       "Sizi bekleyen bir iş yok. Trello kartlarınız ve İncele'de kabul ettiğiniz işler burada görünür.")).foregroundStyle(.secondary)
            } else {
                let shown = all ? rows : Array(rows.prefix(Self.first))
                VStack(spacing: 0) {
                    ForEach(shown.indices, id: \.self) { i in
                        WorkRow(model: model, row: shown[i])
                        if i < shown.count - 1 { Divider() }
                    }
                }.padding(.horizontal, 14).background(Color.secondary.opacity(0.05)).clipShape(RoundedRectangle(cornerRadius: 10))
                if rows.count > Self.first {
                    HStack {
                        if !all { Text(T("\(rows.count - Self.first) more", "\(rows.count - Self.first) iş daha")).foregroundStyle(.secondary) }
                        Button(all ? T("Show fewer", "Daha az göster") : T("Show all", "Tümünü göster")) { all.toggle() }.buttonStyle(.link)
                    }.font(.callout)
                }
            }
            if !owned.isEmpty {
                DisclosureGroup(isExpanded: $showOwned) {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(owned.indices, id: \.self) { i in
                            let note = owned[i]
                            Button { openWork(model, note) } label: {
                                HStack { Text(str(note, "title")).lineLimit(1); Spacer(); Text(dayLabel(str(note, "touched", ""))).font(.caption).foregroundStyle(.secondary) }.contentShape(Rectangle())
                            }.buttonStyle(.plain)
                        }
                    }.padding(.top, 6)
                } label: {
                    Text(T("Your other team notes (\(owned.count))", "Diğer ekip notlarınız (\(owned.count))")).font(.headline)
                }
            }
            if !decisions.isEmpty {
                DisclosureGroup(isExpanded: $showDecisions) {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(decisions.indices, id: \.self) { i in
                            let d = decisions[i]
                            HStack(alignment: .firstTextBaseline, spacing: 8) {
                                Image(systemName: "checkmark.seal").foregroundStyle(.green).font(.caption)
                                Text(inline(str(d, "text"))).lineLimit(2).help(str(d, "text", "")).frame(maxWidth: .infinity, alignment: .leading)
                                Text(dayLabel(str(d, "day", ""))).font(.caption).foregroundStyle(.secondary)
                                Button { openWork(model, ["path": str(d, "digest", ""), "source_id": str(d, "source_id", "")]) } label: { Image(systemName: "doc.text").foregroundStyle(.secondary) }
                                    .buttonStyle(.plain).help(T("Where it came from", "Nereden geldi?"))
                            }
                            // A [[link]] in the decision opens its note, found from the recap it came from.
                            .environment(\.openURL, OpenURLAction { url in
                                guard url.scheme == "carry-note" else { return .systemAction }
                                model.followLink(url.absoluteString.dropFirst("carry-note:".count).removingPercentEncoding ?? "",
                                                 source: str(d, "source_id", ""), from: str(d, "digest", ""))
                                return .handled
                            })
                        }
                    }.padding(.top, 6)
                } label: {
                    Text(T("Recent decisions (\(decisions.count))", "Son kararlar (\(decisions.count))")).font(.headline)
                }
            }
        }
    }
}

struct WorkRow: View {
    @ObservedObject var model: Model
    let row: [String: Any]
    var badges: [[String: Any]] { row["badges"] as? [[String: Any]] ?? [] }
    var done: [[String: Any]] { row["done"] as? [[String: Any]] ?? [] }
    var icon: (String, Color) {
        switch str(badges.first ?? [:], "kind", "") {
        case "trello": return ("square.stack", .blue)
        case "okb": return ("person.2", .purple)
        case "meeting": return ("waveform", .teal)
        default: return ("bubble.left", .orange)
        }
    }
    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: icon.0).foregroundStyle(icon.1).frame(width: 18).padding(.top, 2)
            VStack(alignment: .leading, spacing: 5) {
                Button { openWork(model, row["open"] as? [String: Any] ?? [:]) } label: {
                    Text(str(row, "title")).lineLimit(2).multilineTextAlignment(.leading).frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                }.buttonStyle(.plain).help(str(row, "title", ""))
                FlowLayout(spacing: 6) { ForEach(badges.indices, id: \.self) { i in badge(badges[i]) } }
            }
            VStack(alignment: .trailing, spacing: 6) {
                if let due = trelloDue(str(row, "due", "")) { Text(due.text).font(.caption.weight(.medium)).foregroundStyle(due.late ? .red : .secondary) }
                if !done.isEmpty {
                    Button(T("Done", "Bitti")) { model.run("work_done", ["done": done], quiet: true) { model.work = $0; model.loadSuggestions() } }
                        .controlSize(.small).help(T("Leaves the list; the chat it came from stays as it is.", "Listeden çıkar; geldiği sohbet olduğu gibi kalır."))
                }
            }
        }.padding(.vertical, 10)
    }
    func label(_ b: [String: Any]) -> String {
        switch str(b, "kind", "") {
        case "trello": return ["Trello", str(b, "board", ""), str(b, "list", "")].filter { !$0.isEmpty }.joined(separator: " · ")
        case "okb": return str(b, "state", "") == "handed" ? T("Team notes · handed to you", "Ekip notları · size devredildi") : T("Team notes · waiting for your review", "Ekip notları · inceleme bekliyor")
        case "meeting": return T("Meeting · ", "Toplantı · ") + dayLabel(str(b, "day", ""))
        default: return T("Chat · ", "Sohbet · ") + dayLabel(str(b, "day", ""))
        }
    }
    func badge(_ b: [String: Any]) -> some View {
        Button { openWork(model, b) } label: {
            Text(label(b)).font(.caption).lineLimit(1).padding(.horizontal, 7).padding(.vertical, 2).background(Color.secondary.opacity(0.12)).clipShape(Capsule())
        }.buttonStyle(.plain).help(T("Open", "Aç"))
    }
}

// MARK: - Projects

/// Projects: the owner's effort notes (`type: effort`) and what they record about progress. The
/// core reads them (`efforts`); this page writes nothing. A field a note does not have is not shown.
let intensityOrder = ["on", "ongoing", "simmering", "sleeping"]
func intensityName(_ key: String) -> String {
    switch key {
    case "on": return T("Active", "Aktif")
    case "ongoing": return T("Ongoing", "Süregelen")
    case "simmering": return T("Simmering", "Alttan kaynayan")
    case "sleeping": return T("Sleeping", "Uykuda")
    case "done": return T("Done", "Tamamlanan")
    case "": return T("No intensity", "Yoğunluk yazılmamış")
    default: return key
    }
}
func intensityHint(_ key: String) -> String {
    switch key {
    case "on": return T("being worked on now", "şu an üzerinde çalışılan")
    case "ongoing": return T("recurring, always running", "periyodik, sürekli akan")
    case "simmering": return T("touched now and then", "arada bir dokunulan")
    case "sleeping": return T("paused, not closed", "kapanmamış ama durmuş")
    default: return ""
    }
}
func intensityColor(_ key: String) -> Color {
    switch key {
    case "on": return .green
    case "ongoing": return .teal
    case "simmering": return .orange
    case "done": return .blue
    default: return .gray
    }
}
func stageName(_ key: String) -> String {
    switch key {
    case "active": return T("In progress", "Devam ediyor")
    case "blocked": return T("Blocked", "Engelli")
    case "done": return T("Done", "Tamamlandı")
    case "handed-off": return T("Handed off", "Devredildi")
    case "needs-review": return T("Needs review", "Gözden geçirilmeli")
    default: return key
    }
}
func stageColor(_ key: String) -> Color {
    switch key {
    case "active": return .green
    case "blocked": return .red
    case "done": return .blue
    case "needs-review": return .orange
    default: return .secondary
    }
}
func hoursText(_ hours: Double) -> String {
    let f = NumberFormatter(); f.locale = Lang.locale; f.minimumFractionDigits = 0; f.maximumFractionDigits = 1
    return (f.string(from: NSNumber(value: hours)) ?? "\(hours)") + T(" h", " sa")
}
/// Whole days from an ISO day to today.
func daysSince(_ iso: String) -> Int? {
    let parse = DateFormatter(); parse.locale = Locale(identifier: "en_US_POSIX"); parse.dateFormat = "yyyy-MM-dd"
    guard iso.count >= 10, let day = parse.date(from: String(iso.prefix(10))) else { return nil }
    let cal = Calendar.current
    return cal.dateComponents([.day], from: cal.startOfDay(for: day), to: cal.startOfDay(for: Date())).day
}
/// "today", "3 days ago", "2 weeks ago" for an ISO day.
func daysAgo(_ iso: String) -> String {
    guard let d = daysSince(iso) else { return "" }
    if d <= 0 { return T("today", "bugün") }
    if d == 1 { return T("yesterday", "dün") }
    if d < 14 { return T("\(d) days ago", "\(d) gün önce") }
    if d < 60 { let w = Int((Double(d) / 7).rounded()); return T("\(w) weeks ago", "\(w) hafta önce") }
    if d < 365 { let m = Int((Double(d) / 30).rounded()); return T("\(m) months ago", "\(m) ay önce") }
    let y = Int((Double(d) / 365).rounded()); return T("\(y) years ago", "\(y) yıl önce")
}
/// What the latest activity of an effort was read from.
func evidenceName(_ key: String) -> String {
    switch key {
    case "log": return T("time log entry", "efor kaydı")
    case "source": return T("dated source", "tarihli kaynak")
    case "generated": return T("last written (generated.at)", "son yazım (generated.at)")
    case "recap": return T("chat or meeting item", "sohbet ya da toplantı maddesi")
    case "created": return T("created", "oluşturulma")
    default: return key
    }
}
func flagTitle(_ code: String) -> String {
    switch code {
    case "done_with_open": return T("Marked done, with open boxes", "Tamamlandı görünüyor ama açık madde var")
    case "review_by_passed": return T("Review date passed (review_by)", "Gözden geçirme tarihi geçti (review_by)")
    case "stale": return T("Stale (stale_after passed)", "Bayatladı (stale_after geçti)")
    case "quiet": return T("Marked active, nothing dated for a month", "Aktif görünüyor ama bir aydır tarihli hareket yok")
    default: return code
    }
}
func flagText(_ f: [String: Any]) -> String {
    switch str(f, "code", "") {
    case "done_with_open": let n = Int(num(f, "count")); return T("Marked done, but \(n) boxes are still open", "Tamamlandı görünüyor ama \(n) madde açık")
    case "review_by_passed": return T("Its review date passed on \(str(f, "day", ""))", "Gözden geçirme tarihi \(str(f, "day", "")) günü geçti")
    case "stale": return T("Stale since \(str(f, "day", ""))", "\(str(f, "day", "")) tarihinden beri bayat")
    case "quiet": let n = Int(num(f, "days")); return T("Marked active, but nothing dated for \(n) days", "Aktif görünüyor ama \(n) gündür tarihli bir hareket yok")
    default: return str(f, "code", "")
    }
}
func carryStateName(_ key: String) -> (String, Color) {
    switch key {
    case "accepted": return (T("accepted", "onaylandı"), .green)
    case "unsure": return (T("unsure", "emin değil"), .secondary)
    default: return (T("in review", "incelemede"), .orange)
    }
}
func effortList(_ value: [String: Any], _ key: String) -> [[String: Any]] { value[key] as? [[String: Any]] ?? [] }
func effortDone(_ e: [String: Any]) -> Bool { str(e, "stage", "") == "done" }

struct EffortRef: Identifiable { let id: String }

struct ProjectsView: View {
    @ObservedObject var model: Model
    var scrolls = true
    @AppStorage("projectsTab") private var tab = "projects"
    @AppStorage("projectsTag") private var tag = ""
    @AppStorage("projectsShowAll") private var showAll = false
    @State private var query = ""
    @State private var intensity = ""   // a summary tile picked
    @State private var stage = ""
    @State private var closed: Set<String> = []
    @State private var selected: EffortRef?
    var all: [[String: Any]] { effortList(model.efforts, "efforts") }
    var tags: [String] { model.efforts["tags"] as? [String] ?? [] }
    var sourceId: String { str(model.efforts, "source_id", "") }
    var scoped: [[String: Any]] { tag.isEmpty ? all : all.filter { ($0["tags"] as? [String] ?? []).contains(tag) } }
    var shown: [[String: Any]] {
        let q = query.trimmingCharacters(in: .whitespaces).lowercased(with: Lang.locale)
        return scoped.filter { e in
            if intensity == "done" { if !effortDone(e) { return false } }
            else if !intensity.isEmpty && (str(e, "intensity", "") != intensity || effortDone(e)) { return false }
            if !stage.isEmpty && str(e, "stage", "") != stage { return false }
            if q.isEmpty { return true }
            let text = ["title", "description", "next_action", "waiting_on"].map { str(e, $0, "") }.joined(separator: " ")
                + " " + (e["tags"] as? [String] ?? []).joined(separator: " ")
            return text.lowercased(with: Lang.locale).contains(q)
        }
    }
    var body: some View {
        Group {
            if scrolls { ScrollView { page } } else { page }
        }
        .onAppear { model.loadEfforts() }
        .sheet(item: $selected) { ref in ProjectDetail(model: model, path: ref.id) }
    }
    var page: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 6) {
                Text(pageName("Projects")).font(.largeTitle.bold())
                Text(T("Your effort notes (type: effort): where each stands, what comes next, how much time went in. The page follows your notes as they change; Carry changes none of them.",
                       "Efor notlarınız (type: effort): her biri ne durumda, sırada ne var, ne kadar emek gitti. Sayfa notlarınız değiştikçe kendini günceller; Carry hiçbirini değiştirmez."))
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if model.efforts.isEmpty {
                ProgressView().controlSize(.small)
            } else if all.isEmpty {
                Text(T("No effort notes yet. A note with `type: effort` in its frontmatter (the Effort template) shows up here.",
                       "Henüz efor notu yok. Frontmatter'ında `type: effort` olan notlar (Efor şablonu) burada görünür."))
                    .foregroundStyle(.secondary)
            } else {
                tiles
                HStack(spacing: 12) {
                    Picker("", selection: $tab) {
                        Text(T("Projects", "Projeler")).tag("projects")
                        Text(T("Timeline", "Akış")).tag("timeline")
                        Text(T("Worth a look", "Gözden geçir") + countSuffix(scoped.filter { !($0["flags"] as? [Any] ?? []).isEmpty }.count)).tag("review")
                    }.pickerStyle(.segmented).labelsHidden().fixedSize()
                    if !tags.isEmpty {
                        Picker(T("Tag", "Etiket"), selection: $tag) {
                            Text(T("All tags", "Tüm etiketler")).tag("")
                            ForEach(tags, id: \.self) { t in Text("#" + t).tag(t) }
                        }.labelsHidden().fixedSize()
                    }
                    Spacer()
                }
                switch tab {
                case "timeline": ProjectTimeline(model: model, rows: timelineRows, open: open)
                case "review": reviewList
                default: projectList
                }
            }
        }.padding(30).frame(maxWidth: .infinity, alignment: .leading)
    }
    func countSuffix(_ n: Int) -> String { n > 0 ? " (\(n))" : "" }
    func open(_ path: String) { selected = EffortRef(id: path) }
    var timelineRows: [[String: Any]] {
        let paths = Set(scoped.map { str($0, "path", "") })
        return effortList(model.efforts, "timeline").filter { paths.contains(str($0, "path", "")) }
    }

    // Summary tiles: open efforts by intensity, the blocked and the done ones, this week's logged time.
    var tiles: some View {
        let open = scoped.filter { !effortDone($0) }
        let week = timelineRows.filter { (daysSince(str($0, "day", "")) ?? 99) < 7 }
        let weekHours = week.reduce(0.0) { $0 + num($1, "hours") }
        let missing = week.filter { $0["hours"] == nil || $0["hours"] is NSNull }.count
        return FlowLayout(spacing: 10) {
            ForEach(intensityOrder, id: \.self) { key in
                tile(key, count: open.filter { str($0, "intensity", "") == key }.count, label: intensityName(key), color: intensityColor(key), picked: intensity == key && stage.isEmpty) {
                    stage = ""; intensity = intensity == key ? "" : key; tab = "projects"
                    if key == "sleeping" { showAll = true }
                }
            }
            let blocked = open.filter { str($0, "stage", "") == "blocked" }.count
            if blocked > 0 {
                tile("blocked", count: blocked, label: stageName("blocked"), color: .red, picked: stage == "blocked") {
                    intensity = ""; stage = stage == "blocked" ? "" : "blocked"; tab = "projects"
                }
            }
            tile("done", count: scoped.filter(effortDone).count, label: intensityName("done"), color: .blue, picked: intensity == "done") {
                stage = ""; intensity = intensity == "done" ? "" : "done"; showAll = true; tab = "projects"
            }
            VStack(alignment: .leading, spacing: 4) {
                Text(hoursText(weekHours)).font(.title2.weight(.semibold))
                Text(T("logged in the last 7 days", "son 7 günde kayıtlı efor") + (missing > 0 ? T(" · \(missing) without a duration", " · \(missing) kayıtta süre yok") : ""))
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }.padding(12).frame(width: 190, height: 74, alignment: .topLeading)
                .background(Color.secondary.opacity(0.06)).clipShape(RoundedRectangle(cornerRadius: 10))
        }
    }
    func tile(_ key: String, count: Int, label: String, color: Color, picked: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 4) {
                Text("\(count)").font(.title2.weight(.semibold))
                HStack(spacing: 5) { Circle().fill(color).frame(width: 7, height: 7); Text(label).font(.caption).foregroundStyle(.secondary) }
            }.padding(12).frame(width: 130, height: 74, alignment: .topLeading)
                .background(Color.secondary.opacity(0.06)).clipShape(RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(picked ? Color.accentColor : .clear, lineWidth: 2))
                .contentShape(Rectangle())
        }.buttonStyle(.plain).help(T("Show only these", "Yalnız bunları göster"))
    }

    // Efforts grouped by intensity; the sleeping and the done ones on request.
    var projectList: some View {
        let list = shown
        var groups: [(String, [[String: Any]])] = intensityOrder.map { key in (key, list.filter { str($0, "intensity", "") == key && !effortDone($0) }) }
        let other = list.filter { !intensityOrder.contains(str($0, "intensity", "")) && !effortDone($0) }
        if !other.isEmpty { groups.append(("", other)) }
        groups.append(("done", list.filter(effortDone)))
        let hidden: (String) -> Bool = { key in (key == "sleeping" || key == "done") && !showAll && intensity != key }
        let hiddenCount = groups.filter { hidden($0.0) }.reduce(0) { $0 + $1.1.count }
        return VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 12) {
                TextField(T("Search projects: title, next step, tag…", "Projelerde ara: başlık, sıradaki adım, etiket…"), text: $query)
                    .textFieldStyle(.roundedBorder).frame(maxWidth: 340)
                Toggle(T("Sleeping and done", "Uykudakiler ve tamamlananlar"), isOn: $showAll).toggleStyle(.checkbox)
                if !intensity.isEmpty || !stage.isEmpty {
                    Button { intensity = ""; stage = "" } label: {
                        Label(stage.isEmpty ? intensityName(intensity) : stageName(stage), systemImage: "xmark.circle.fill")
                    }.buttonStyle(.borderless).help(T("Show all", "Tümünü göster"))
                }
                Spacer()
            }
            let visible = groups.filter { !$0.1.isEmpty && !hidden($0.0) }
            ForEach(visible.indices, id: \.self) { i in section(visible[i].0, sorted(visible[i].1)) }
            if list.isEmpty { Text(T("No project matches.", "Eşleşen proje yok.")).foregroundStyle(.secondary) }
            if hiddenCount > 0 {
                Text(T("\(hiddenCount) sleeping or done projects are hidden.", "\(hiddenCount) uykudaki ya da tamamlanmış proje gizli."))
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
    }
    func sorted(_ list: [[String: Any]]) -> [[String: Any]] {
        list.sorted { a, b in
            let pa = Int(str(a, "priority", "")) ?? 9, pb = Int(str(b, "priority", "")) ?? 9
            if pa != pb { return pa < pb }
            return str(a, "activity", "") > str(b, "activity", "")
        }
    }
    func section(_ key: String, _ items: [[String: Any]]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Button {
                if closed.contains(key) { closed.remove(key) } else { closed.insert(key) }
            } label: {
                HStack(spacing: 7) {
                    Image(systemName: closed.contains(key) ? "chevron.right" : "chevron.down").font(.caption).foregroundStyle(.secondary).frame(width: 10)
                    Circle().fill(intensityColor(key)).frame(width: 8, height: 8)
                    Text(intensityName(key)).font(.headline)
                    Text("\(items.count)").foregroundStyle(.secondary)
                    if !intensityHint(key).isEmpty { Text("· " + intensityHint(key)).font(.callout).foregroundStyle(.tertiary) }
                }.contentShape(Rectangle())
            }.buttonStyle(.plain)
            if !closed.contains(key) {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 300, maximum: 560), spacing: 12, alignment: .top)], alignment: .leading, spacing: 12) {
                    ForEach(items.indices, id: \.self) { i in
                        ProjectCard(effort: items[i]) { open(str(items[i], "path", "")) }
                    }
                }
            }
        }
    }

    // What the notes say is worth a look, grouped; Carry changes nothing.
    var reviewList: some View {
        let codes = ["quiet", "done_with_open", "review_by_passed", "stale"]
        let flagged = scoped.filter { !($0["flags"] as? [Any] ?? []).isEmpty }
        return VStack(alignment: .leading, spacing: 16) {
            Text(T("Carry changes no note. These are places in your effort notes worth a look; fix them in the note and this page follows.",
                   "Carry hiçbir notu değiştirmez. Bunlar efor notlarınızda gözden geçirmeye değer yerler; düzeltmeyi notta yaparsınız, sayfa kendini günceller."))
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if flagged.isEmpty { Text(T("Nothing to look at.", "Gözden geçirilecek bir şey yok.")).foregroundStyle(.secondary) }
            ForEach(codes, id: \.self) { code in
                let hits = flagged.compactMap { e -> ([String: Any], [String: Any])? in
                    guard let f = effortList(e, "flags").first(where: { str($0, "code", "") == code }) else { return nil }
                    return (e, f)
                }
                if !hits.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack { Text(flagTitle(code)).font(.headline); Text("\(hits.count)").foregroundStyle(.secondary) }
                        ForEach(hits.indices, id: \.self) { i in
                            HStack(alignment: .firstTextBaseline) {
                                Button(str(hits[i].0, "title", "")) { open(str(hits[i].0, "path", "")) }.buttonStyle(.link)
                                Text(flagText(hits[i].1)).font(.callout).foregroundStyle(.secondary)
                                Spacer()
                            }
                        }
                    }
                }
            }
        }
    }
}

struct ProjectCard: View {
    let effort: [String: Any]
    let open: () -> Void
    var checks: [String: Any] { effort["checks"] as? [String: Any] ?? [:] }
    var body: some View {
        let stage = str(effort, "stage", ""), next = str(effort, "next_action", ""), waiting = str(effort, "waiting_on", "")
        let description = str(effort, "description", "")
        return Button(action: open) {
            VStack(alignment: .leading, spacing: 7) {
                HStack(spacing: 6) {
                    if !stage.isEmpty { Badge(text: stageName(stage), color: stageColor(stage)) }
                    if !stage.isEmpty && effort["review_required"] as? Bool == true { Unverified() }
                    Spacer()
                    Text(daysAgo(str(effort, "activity", ""))).font(.caption).foregroundStyle(.secondary)
                        .help(T("Latest activity: ", "Son hareket: ") + str(effort, "activity", "") + " (" + evidenceName(str(effort, "activity_from", "")) + ")")
                }
                Text(str(effort, "title", "")).font(.headline).lineLimit(2).multilineTextAlignment(.leading)
                if !next.isEmpty {
                    (Text(T("Next: ", "Sıradaki: ")).fontWeight(.semibold).foregroundColor(.primary) + Text(inline(next)))
                        .font(.callout).foregroundColor(.secondary).lineLimit(2)
                }
                if !waiting.isEmpty {
                    (Text(T("Waiting for: ", "Bekleniyor: ")).fontWeight(.semibold).foregroundColor(.orange) + Text(inline(waiting)))
                        .font(.callout).foregroundColor(.secondary).lineLimit(2)
                }
                if next.isEmpty && waiting.isEmpty && !description.isEmpty {
                    Text(inline(description)).font(.callout).foregroundStyle(.secondary).lineLimit(2)
                }
                Spacer(minLength: 0)
                footer
            }.padding(13).frame(maxWidth: .infinity, minHeight: 132, alignment: .topLeading)
                .background(Color.secondary.opacity(0.06)).clipShape(RoundedRectangle(cornerRadius: 10)).contentShape(Rectangle())
        }.buttonStyle(.plain)
    }
    var footer: some View {
        let done = Int(num(checks, "done")), open = Int(num(checks, "open"))
        let entries = Int(num(effort, "entries")), hours = num(effort, "hours")
        let chats = effortList(effort, "carry").count, flags = effortList(effort, "flags")
        return HStack(spacing: 14) {
            if done + open > 0 {
                HStack(spacing: 6) {
                    ZStack(alignment: .leading) {
                        Capsule().fill(Color.secondary.opacity(0.2))
                        Capsule().fill(Color.green).frame(width: 50 * CGFloat(done) / CGFloat(done + open))
                    }.frame(width: 50, height: 4)
                    Text(T("\(done)/\(done + open) boxes", "\(done)/\(done + open) madde"))
                }.help(T("Ticked boxes / all boxes", "İşaretli madde / tüm maddeler"))
            }
            if entries > 0 {
                Label(hours > 0 ? hoursText(hours) : T("\(entries) entries", "\(entries) kayıt"), systemImage: "clock")
                    .help(T("Sum of the time log's \(entries) entries", "Efor kaydındaki \(entries) satırın toplamı"))
            }
            if chats > 0 { Label("\(chats)", systemImage: "bubble.left").help(T("Chat and meeting items linked to this note", "Bu nota bağlanan sohbet ve toplantı maddeleri")) }
            if !flags.isEmpty { Label("\(flags.count)", systemImage: "exclamationmark.triangle").foregroundStyle(.orange).help(flags.map(flagText).joined(separator: "\n")) }
            Spacer(minLength: 0)
        }.font(.caption).foregroundStyle(.secondary).labelStyle(.titleAndIcon)
    }
}

/// The stage as recorded, not yet checked against a source (`review_required`).
struct Unverified: View {
    var body: some View {
        Text(T("unverified", "doğrulanmadı")).font(.caption2).foregroundStyle(.secondary)
            .padding(.horizontal, 6).padding(.vertical, 1)
            .overlay(Capsule().strokeBorder(Color.secondary.opacity(0.5), style: StrokeStyle(lineWidth: 1, dash: [2, 2])))
            .help(T("The stage has not been checked against a source yet (review_required).", "Aşama henüz bir kaynakla doğrulanmadı (review_required)."))
    }
}

/// What was done, day by day, from the effort notes' time logs.
struct ProjectTimeline: View {
    @ObservedObject var model: Model
    let rows: [[String: Any]]
    let open: (String) -> Void
    var body: some View {
        let cal = Calendar(identifier: .iso8601)
        let today = Date()
        let weekStart = cal.dateInterval(of: .weekOfYear, for: today)?.start ?? today
        let sinceWeek = cal.dateComponents([.day], from: weekStart, to: cal.startOfDay(for: today)).day ?? 0
        let monthDay = cal.component(.day, from: today) - 1
        let sums: [(String, [[String: Any]])] = [
            (T("This week", "Bu hafta"), rows.filter { (daysSince(str($0, "day", "")) ?? 999) <= sinceWeek }),
            (T("Last week", "Geçen hafta"), rows.filter { let d = daysSince(str($0, "day", "")) ?? 999; return d > sinceWeek && d <= sinceWeek + 7 }),
            (T("This month", "Bu ay"), rows.filter { (daysSince(str($0, "day", "")) ?? 999) <= monthDay }),
            (T("Last 30 days", "Son 30 gün"), rows.filter { (daysSince(str($0, "day", "")) ?? 999) < 30 }),
        ]
        let recent = rows.filter { (daysSince(str($0, "day", "")) ?? 999) <= 60 }
        let days = Array(Set(recent.map { str($0, "day", "") })).sorted(by: >)
        return VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 10) {
                ForEach(sums.indices, id: \.self) { i in
                    let missing = sums[i].1.filter { $0["hours"] == nil || $0["hours"] is NSNull }.count
                    VStack(alignment: .leading, spacing: 3) {
                        Text(sums[i].0).font(.caption).foregroundStyle(.secondary)
                        Text(hoursText(sums[i].1.reduce(0.0) { $0 + num($1, "hours") })).font(.title3.weight(.semibold))
                        if missing > 0 { Text(T("\(missing) without a duration", "\(missing) kayıtta süre yok")).font(.caption2).foregroundStyle(.orange) }
                    }.padding(10).frame(minWidth: 120, alignment: .leading).background(Color.secondary.opacity(0.06)).clipShape(RoundedRectangle(cornerRadius: 8))
                }
            }
            Text(T("From the time logs in your effort notes, the last 60 days. Durations as the notes give them; only the duration at the start of a cell is read, and an entry without one (or with a range) adds nothing.",
                   "Efor notlarınızdaki zaman kayıtlarından, son 60 gün. Süreler notlarda yazıldığı gibi; yalnız hücrenin başındaki süre okunur, süresi olmayan ya da aralık olarak yazılmış kayıt toplama girmez."))
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if days.isEmpty { Text(T("No time logged in the last 60 days.", "Son 60 günde efor kaydı yok.")).foregroundStyle(.secondary) }
            ForEach(days, id: \.self) { day in
                let entries = recent.filter { str($0, "day", "") == day }
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(dayLabel(day, weekday: true)).font(.headline)
                        let total = entries.reduce(0.0) { $0 + num($1, "hours") }
                        if total > 0 { Text(hoursText(total)).foregroundStyle(.secondary) }
                    }
                    VStack(spacing: 0) {
                        ForEach(entries.indices, id: \.self) { i in
                            TimelineRow(row: entries[i]) { open(str(entries[i], "path", "")) }
                            if i < entries.count - 1 { Divider() }
                        }
                    }.padding(.horizontal, 12).background(Color.secondary.opacity(0.05)).clipShape(RoundedRectangle(cornerRadius: 8))
                }
            }
        }
    }
}

struct TimelineRow: View {
    let row: [String: Any]
    let open: () -> Void
    var body: some View {
        let hours = row["hours"] as? NSNumber
        return HStack(alignment: .firstTextBaseline, spacing: 12) {
            Button(action: open) { Text(str(row, "title", "")).fontWeight(.semibold).multilineTextAlignment(.leading).lineLimit(2).fixedSize(horizontal: false, vertical: true) }
                .buttonStyle(.plain).frame(width: 230, alignment: .leading).help(T("Open the project", "Projeyi aç"))
            Text(hours.map { hoursText($0.doubleValue) } ?? str(row, "duration", "")).foregroundStyle(.secondary).frame(width: 60, alignment: .trailing)
            Text(inline(str(row, "text", ""))).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading).fixedSize(horizontal: false, vertical: true)
        }.font(.callout).padding(.vertical, 8)
    }
}

/// One effort in full: its fields, open boxes, time log and the chat items linked to it.
struct ProjectDetail: View {
    @ObservedObject var model: Model
    let path: String
    var scrolls = true
    @Environment(\.dismiss) private var dismiss
    var effort: [String: Any] { effortList(model.efforts, "efforts").first { str($0, "path", "") == path } ?? [:] }
    var sourceId: String { str(model.efforts, "source_id", "") }
    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .top, spacing: 12) {
                Text(str(effort, "title", "")).font(.title2.bold()).fixedSize(horizontal: false, vertical: true)
                Spacer()
                Button(T("Open note", "Notu aç")) { dismiss(); model.openNote(path, source: sourceId.isEmpty ? nil : sourceId) }
                Button(T("Close", "Kapat")) { dismiss() }.keyboardShortcut(.cancelAction)
            }.padding(20)
            Divider()
            if scrolls { ScrollView { content } } else { content }
        }.frame(minWidth: 600, idealWidth: 680, minHeight: 480, idealHeight: 720)
        // A [[link]] in the text opens its note.
        .environment(\.openURL, OpenURLAction { url in
            guard url.scheme == "carry-note" else { return .systemAction }
            dismiss()
            model.followLink(url.absoluteString.dropFirst("carry-note:".count).removingPercentEncoding ?? "", source: sourceId, from: path)
            return .handled
        })
    }
    var content: some View {
        let checks = effort["checks"] as? [String: Any] ?? [:]
        let openItems = checks["open_items"] as? [String] ?? [], doneItems = checks["done_items"] as? [String] ?? []
        let rows = effortList(effort, "rows"), chats = effortList(effort, "carry"), flags = effortList(effort, "flags")
        let tags = effort["tags"] as? [String] ?? []
        return VStack(alignment: .leading, spacing: 20) {
            if !tags.isEmpty || effort["draft"] as? Bool == true {
                FlowLayout(spacing: 6) {
                    ForEach(tags, id: \.self) { Badge(text: "#" + $0) }
                    if effort["draft"] as? Bool == true { Badge(text: T("draft note", "taslak not")) }
                }
            }
            let description = str(effort, "description", "")
            if !description.isEmpty { Text(inline(description)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
            fields
            if !flags.isEmpty {
                block(T("Worth a look", "Gözden geçirilecek")) {
                    ForEach(flags.indices, id: \.self) { i in Label(flagText(flags[i]), systemImage: "exclamationmark.triangle").foregroundStyle(.orange) }
                }
            }
            if !openItems.isEmpty || !doneItems.isEmpty {
                let done = Int(num(checks, "done")), open = Int(num(checks, "open"))
                block(T("Checklist · \(done)/\(done + open) ticked", "Checklist · \(done)/\(done + open) işaretli")) {
                    ForEach(openItems.indices, id: \.self) { i in
                        HStack(alignment: .firstTextBaseline, spacing: 8) { Image(systemName: "square").foregroundStyle(.secondary); Text(inline(openItems[i])).fixedSize(horizontal: false, vertical: true) }
                    }
                    if !doneItems.isEmpty {
                        DisclosureGroup(T("Last \(doneItems.count) ticked", "Son işaretlenen \(doneItems.count) madde")) {
                            VStack(alignment: .leading, spacing: 6) {
                                ForEach(Array(doneItems.indices.reversed()), id: \.self) { i in
                                    HStack(alignment: .firstTextBaseline, spacing: 8) { Image(systemName: "checkmark.square.fill").foregroundStyle(.green); Text(inline(doneItems[i])).fixedSize(horizontal: false, vertical: true) }
                                }
                            }.padding(.top, 6)
                        }.foregroundStyle(.secondary)
                    }
                }
            }
            if !rows.isEmpty {
                let missing = Int(num(effort, "missing"))
                block(T("Time log · ", "Efor kayıtları · ") + hoursText(num(effort, "hours")) + T(" in \(Int(num(effort, "entries"))) entries", " · \(Int(num(effort, "entries"))) kayıt")
                      + (missing > 0 ? T(" · \(missing) without a duration", " · \(missing) kayıtta süre yok") : "")) {
                    Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 8) {
                        ForEach(rows.indices, id: \.self) { i in
                            GridRow {
                                Text(str(rows[i], "date", "")).foregroundStyle(.secondary).fixedSize()
                                Text(str(rows[i], "duration", "")).foregroundStyle(.secondary).fixedSize()
                                Text(inline(str(rows[i], "text", ""))).fixedSize(horizontal: false, vertical: true)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }.font(.callout)
                        }
                    }
                }
            }
            block(T("From chats and meetings · last 45 days", "Sohbet ve toplantılardan · son 45 gün")) {
                if chats.isEmpty {
                    Text(T("No chat or meeting item is linked to this note.", "Bu nota bağlanan sohbet ya da toplantı maddesi yok.")).foregroundStyle(.secondary)
                }
                ForEach(chats.indices, id: \.self) { i in ChatItemRow(model: model, item: chats[i], sourceId: sourceId) { dismiss() } }
            }
        }.padding(20).frame(maxWidth: .infinity, alignment: .leading)
    }
    var fields: some View {
        let intensity = str(effort, "intensity", ""), stage = str(effort, "stage", "")
        let activity = str(effort, "activity", "")
        var pairs: [(String, String)] = []
        func add(_ label: String, _ value: String) { if !value.isEmpty { pairs.append((label, value)) } }
        add(T("Intensity", "Yoğunluk"), intensity.isEmpty ? "" : intensityName(intensity))
        add(T("Stage", "Aşama"), stage.isEmpty ? "" : stageName(stage) + (effort["review_required"] as? Bool == true ? T(" (unverified)", " (doğrulanmadı)") : ""))
        add(T("Why this stage", "Aşama dayanağı"), str(effort, "stage_basis", ""))
        add(T("Next", "Sıradaki"), str(effort, "next_action", ""))
        add(T("Waiting for", "Bekleniyor"), str(effort, "waiting_on", ""))
        add(T("Priority", "Öncelik"), str(effort, "priority", "") + (str(effort, "focus_week", "").isEmpty ? "" : T(" · focus week ", " · odak haftası ") + str(effort, "focus_week", "")))
        add(T("Latest activity", "Son hareket"), activity.isEmpty ? "" : daysAgo(activity) + " · " + activity + " (" + evidenceName(str(effort, "activity_from", "")) + ")")
        add(T("Review by", "Gözden geçirme"), str(effort, "review_by", ""))
        add(T("Started", "Başlangıç"), str(effort, "created", ""))
        return Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 14, verticalSpacing: 8) {
            ForEach(pairs.indices, id: \.self) { i in
                GridRow {
                    Text(pairs[i].0).foregroundStyle(.secondary).gridColumnAlignment(.leading)
                    Text(inline(pairs[i].1)).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }
    func block<Content: View>(_ title: String, @ViewBuilder _ body: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title.uppercased(with: Lang.locale)).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            body()
        }
    }
}

struct ChatItemRow: View {
    @ObservedObject var model: Model
    let item: [String: Any]
    let sourceId: String
    let close: () -> Void
    var body: some View {
        let state = carryStateName(str(item, "state", ""))
        return HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(dayLabel(str(item, "day", ""))).font(.caption).foregroundStyle(.secondary).frame(width: 64, alignment: .leading)
            VStack(alignment: .leading, spacing: 4) {
                Text(inline(str(item, "text", ""))).fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 6) {
                    Badge(text: state.0, color: state.1)
                    if !str(item, "kind", "").isEmpty { Badge(text: str(item, "kind", "")) }
                    if item["meeting"] as? Bool == true { Badge(text: T("meeting", "toplantı"), color: .teal) }
                    Button(T("Recap", "Özet")) { close(); model.openNote(str(item, "recap", ""), source: sourceId.isEmpty ? nil : sourceId) }
                        .buttonStyle(.link).font(.caption).help(T("Open the recap it came from", "Geldiği özeti aç"))
                }
            }
        }
    }
}

/// Inbox drafts are named for uniqueness ("2026-10-12 — session codex 01a12c05", before 0.14 "— harvest …", "2026-10-15 —
/// toplantı 1647 — Toplantı"); people see who and when instead. Other notes keep their title.
let inboxNamePattern = try? NSRegularExpression(pattern: #"^(\d{4}-\d{2}-\d{2}) — (?:(?:session|harvest) (\w+) [0-9a-f]+|(?:toplantı|meeting) (\d{2})(\d{2})(?: — (.*?))?)( \(\d+\))?$"#)
func displayTitle(_ f: [String: Any]) -> String {
    let title = str(f, "title", str(f, "name"))
    let path = str(f, "path", "")
    guard path.hasPrefix("+/"), let re = inboxNamePattern else { return title }
    let stem = URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent
    guard let m = re.firstMatch(in: stem, range: NSRange(stem.startIndex..., in: stem)) else { return title }
    func group(_ i: Int) -> String { Range(m.range(at: i), in: stem).map { String(stem[$0]) } ?? "" }
    let parse = DateFormatter(); parse.dateFormat = "yyyy-MM-dd"; parse.locale = Locale(identifier: "en_US_POSIX")
    guard let date = parse.date(from: group(1)) else { return title }
    let out = DateFormatter(); out.locale = Lang.locale; out.setLocalizedDateFormatFromTemplate("d MMMM")
    let day = out.string(from: date) + group(6)
    let client = group(2)
    if !client.isEmpty {
        // The chat's own name, as Claude Code or Codex lists it ("mac mini ssh bağlantısı"), when Carry found one.
        let topic = str(f, "topic", "")
        if !topic.isEmpty { return topic.prefix(1).uppercased(with: Lang.locale) + String(topic.dropFirst()) + " · " + day }
        let name = client == "claude" ? "Claude" : client == "codex" ? "Codex" : client.capitalized
        return T("\(name) chat · \(day)", "\(name) sohbeti · \(day)")
    }
    let topic = group(5)
    if topic.isEmpty || ["Toplantı", "Meeting"].contains(topic) { return T("Meeting · \(day) \(group(3)):\(group(4))", "Toplantı · \(day) \(group(3)):\(group(4))") }
    return T("Meeting: \(topic) · \(day)", "Toplantı: \(topic) · \(day)")
}

/// One file of the Notes list with everything the list filters, sorts and shows read out of
/// its dictionary once.
struct NoteItem: Identifiable, Equatable {
    let path: String, title: String, folder: String, top: String, modified: Double
    let draft: Bool, system: Bool, indexed: Bool, indexState: String, locked: Bool, approvable: Bool, review: Bool, digest: Bool
    /// Lowercased path, title, summary and type, for the name filter.
    let haystack: String
    var id: String { path }
    init(_ f: [String: Any]) {
        path = str(f, "path"); title = displayTitle(f); folder = str(f, "folder", "")
        top = path.contains("/") ? String(path[..<path.firstIndex(of: "/")!]) : ""
        modified = num(f, "modified")
        draft = f["draft"] as? Bool == true; system = f["system"] as? Bool == true; indexed = f["indexed"] as? Bool != false
        indexState = str(f, "index_state", ""); locked = f["locked"] as? Bool == true
        approvable = f["approvable"] as? Bool == true; review = f["review"] as? Bool == true; digest = f["digest"] as? Bool == true
        haystack = [path, title, str(f, "title", ""), str(f, "summary", ""), str(f, "type", "")].joined(separator: " ").lowercased()
    }
}

/// The digest's own count line ("x: 1 new, 0 conflict, 0 already recorded") repeats the item list.
func isDigestCount(_ summary: String) -> Bool {
    summary.range(of: #": \d+ new, \d+ conflict, \d+ already recorded$"#, options: .regularExpression) != nil
}

/// Folder names people did not choose themselves get a word of explanation.
func folderLabel(_ name: String) -> String {
    switch name {
    case "+": return T("+ (Inbox)", "+ (Gelen kutusu)")
    case "(root)": return T("Main folder", "Ana klasör")
    case "workbench": return T("workbench (background work)", "workbench (arka plan işleri)")
    default: return name
    }
}

/// "20 Oct" for a Trello due date, and whether it has passed.
func trelloDue(_ iso: String) -> (text: String, late: Bool)? {
    let parse = ISO8601DateFormatter(); parse.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    guard let date = parse.date(from: iso) else { return nil }
    let out = DateFormatter(); out.locale = Lang.locale; out.setLocalizedDateFormatFromTemplate("d MMM")
    return (out.string(from: date), date < Date())
}

/// Which Trello boards Home shows and from which day. Saved at once; the cards are not fetched again.
struct TrelloSettings: View {
    @ObservedObject var model: Model
    static let day: DateFormatter = { let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyy-MM-dd"; return f }()
    var boards: [[String: Any]] { model.trello["boards"] as? [[String: Any]] ?? [] }
    var since: String { str(model.trello, "since", "") }
    var shownIds: [String] { boards.filter { $0["shown"] as? Bool == true }.map { str($0, "id", "") } }
    func save(boards ids: [String], since day: String) {
        model.run("trello_settings", ["boards": ids, "since": day], quiet: true) { model.trello = $0 }
    }
    var body: some View {
        GroupBox(T("Connection", "Bağlantı")) {
            TrelloConnect(model: model).padding(12).frame(maxWidth: .infinity, alignment: .leading)
        }
        if model.trelloConnected && model.trello["connected"] as? Bool == true {
            GroupBox(T("Boards", "Panolar")) {
                VStack(alignment: .leading, spacing: 10) {
                    Text(T("Home shows the open cards assigned to you on these boards. Cards in a Done list are left out.",
                           "Ana sayfa bu panolarda size atanmış açık kartları gösterir. Done listesindeki kartlar gösterilmez.")).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    ForEach(boards.indices, id: \.self) { i in
                        let board = boards[i], id = str(board, "id", "")
                        Toggle(isOn: Binding(get: { board["shown"] as? Bool == true },
                                             set: { on in save(boards: on ? shownIds + [id] : shownIds.filter { $0 != id }, since: since) })) {
                            HStack(spacing: 6) {
                                Text(str(board, "name", ""))
                                Text(T("\(Int(num(board, "cards"))) cards", "\(Int(num(board, "cards"))) kart")).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                    Divider()
                    HStack {
                        Toggle(T("Hide cards older than", "Şu tarihten eski kartları gizle"), isOn: Binding(get: { !since.isEmpty }, set: { on in
                            let start = Calendar.current.date(from: Calendar.current.dateComponents([.year], from: Date())) ?? Date()
                            save(boards: shownIds, since: on ? Self.day.string(from: start) : "") }))
                        DatePicker(T("Day", "Gün"), selection: Binding(get: { Self.day.date(from: since) ?? Date() },
                                                                      set: { save(boards: shownIds, since: Self.day.string(from: $0)) }),
                                   displayedComponents: .date).labelsHidden().fixedSize().disabled(since.isEmpty)
                    }
                    Text(T("A card's day is its due date, or its latest change when it has none.",
                           "Kartın günü son tarihidir; son tarihi yoksa son değiştiği gündür.")).font(.caption).foregroundStyle(.secondary)
                }.padding(12).frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }
}

/// Every fold opens from its whole title row: macOS opens one only from its small arrow, so a click
/// on the title (on "Advanced", say) did nothing.
struct WholeRowDisclosure: DisclosureGroupStyle {
    func makeBody(configuration: Configuration) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Button { withAnimation(.easeInOut(duration: 0.15)) { configuration.isExpanded.toggle() } } label: {
                HStack(spacing: 6) {
                    Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                        .rotationEffect(.degrees(configuration.isExpanded ? 90 : 0))
                    configuration.label
                    Spacer(minLength: 0)
                }.contentShape(Rectangle())
            }.buttonStyle(.plain)
            if configuration.isExpanded { configuration.content.padding(.leading, 18) }
        }
    }
}

/// Trello in one click, the same in the sign-in sheet and in Settings › Trello: the browser opens
/// Trello's page, the person allows Carry, and Carry keeps the permission on its own. Nobody types a
/// key or a token; without the team's key in the team notes there is only an explanation.
struct TrelloConnect: View {
    @ObservedObject var model: Model
    var body: some View {
        let state = str(model.trelloLogin, "state", "idle")
        VStack(alignment: .leading, spacing: 10) {
            if model.trelloConnected {
                HStack {
                    let user = str(model.trello, "username", "")
                    Label(user.isEmpty ? T("Connected", "Bağlı") : T("Connected as @\(user)", "@\(user) olarak bağlı"), systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                    Spacer()
                    Button(T("Disconnect", "Bağlantıyı kes")) { model.run("trello_disconnect") { model.profileChanged($0) } }
                }
            } else if !model.trelloKeyKnown {
                // The key reaches this Mac with the team notes: syncing them is the one thing to do here.
                let team = model.sources.first { str($0, "scope", "") == "team" && $0["github"] is [String: Any] }
                let syncing = str(model.job, "state") == "running" && str(model.job, "action", "") == "github_sync"
                Text(T("The team's Trello key is not in Carry's copy of the team notes yet. If it was just added there, sync the team notes; Carry also does it by itself every few minutes.",
                       "Ekibin Trello anahtarı Carry'deki ekip notlarında henüz yok. Anahtar oraya yeni eklendiyse ekip notlarını eşitleyin; Carry bunu birkaç dakikada bir kendisi de yapar."))
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                if let team {
                    HStack(spacing: 8) {
                        if syncing { ProgressView().controlSize(.small); Text(T("Syncing the team notes…", "Ekip notları eşitleniyor…")).foregroundStyle(.secondary) }
                        Spacer()
                        Button(T("Sync the team notes now", "Ekip notlarını şimdi eşitle")) {
                            model.run("github_sync", ["source_id": str(team, "source_id", "")]) { model.job = $0 }
                        }.disabled(syncing)
                    }
                }
            } else if model.trelloWaiting {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(state == "checking" ? T("Checking with Trello…", "Trello ile doğrulanıyor…")
                                             : T("Trello opened in your browser. Click Allow there; Carry connects by itself.", "Trello tarayıcıda açıldı. Orada İzin ver'e basın; Carry kendiliğinden bağlanır."))
                        .fixedSize(horizontal: false, vertical: true)
                }
                HStack {
                    Button(T("Open the page again", "Sayfayı yeniden aç")) { model.openTrelloPage() }.disabled(state == "checking")
                    Spacer()
                    Button(T("Cancel", "Vazgeç")) { model.cancelTrello() }.disabled(state == "checking")
                }
            } else {
                if state == "failed" {
                    Text(UIError(str(model.trelloLogin, "error", "")).localizedDescription).foregroundStyle(.red).font(.callout).fixedSize(horizontal: false, vertical: true)
                } else if model.trelloRevoked {
                    Text(UIError("trello_unauthorized").localizedDescription).foregroundStyle(.orange).font(.callout).fixedSize(horizontal: false, vertical: true)
                }
                HStack {
                    Text(T("Not connected. Carry asks Trello only for permission to read.", "Bağlı değil. Carry Trello'dan yalnız okuma izni ister.")).foregroundStyle(.secondary)
                    Spacer()
                    Button(state == "failed" ? T("Try again", "Yeniden dene") : T("Connect to Trello", "Trello'ya bağlan")) { model.connectTrello() }.buttonStyle(.borderedProminent)
                }
            }
        }
    }
}

struct HarvestSummary: View {
    @ObservedObject var model: Model
    var body: some View {
        let schedule = model.vault["schedule"] as? [String: Any] ?? [:]
        let running = model.harvest["running"] as? Bool == true
        GroupBox(T("Chat notes", "Sohbet notları")) {
            VStack(alignment: .leading, spacing: 10) {
                if schedule["installed"] as? Bool == true && schedule["this_workspace"] as? Bool == false {
                    Text(T("The evening run is set up for another Carry setup on this Mac.", "Akşam otomatik not çıkarma, bu Mac'teki başka bir Carry kurulumu için açık.")).foregroundStyle(.secondary)
                } else if schedule["installed"] as? Bool == true {
                    Text(T("Every evening at \(String(format: "%02d:%02d", Int(num(schedule, "hour")), Int(num(schedule, "minute")))) · drafts in \(languageName(str(model.vault, "draft_language", "English")))", "Her akşam \(String(format: "%02d:%02d", Int(num(schedule, "hour")), Int(num(schedule, "minute")))) · taslak dili: \(languageName(str(model.vault, "draft_language", "English")))")
                         + ((model.assistants["chat_end"] as? Bool == true) ? T(". Also when a chat ends.", ". Sohbet bitince de.") : "."))
                    if schedule["loaded"] as? Bool == false { Text(L("launchd has not loaded this job. Save the schedule again on the Harvest tab.")).foregroundStyle(.orange).font(.callout) }
                } else if model.assistants["chat_end"] as? Bool == true { Text(T("Notes are taken when a chat ends. The nightly run is off.", "Sohbet bitince not çıkarılır. Gecelik çalışma kapalı.")) }
                else { Text(T("Off. Turn on the nightly run in settings so your chats become notes.", "Kapalı. Sohbetlerinizin nota dönüşmesi için ayarlardan gecelik çalışmayı açın.")) }
                if !running, model.harvest["drafts"] != nil {
                    let drafts = (model.harvest["drafts"] as? [String] ?? []).count
                    FlowLayout {
                        Text(drafts > 0 ? T("Last run: \(drafts) new draft(s).", "Son çalıştırma: \(drafts) yeni taslak.") : T("Last run: no new drafts.", "Son çalıştırma: yeni taslak yok.")).font(.callout).foregroundStyle(.secondary)
                        if drafts > 0 { Button(T("Review", "İncele")) { model.page = "Review" }.buttonStyle(.link) }
                    }
                }
                FlowLayout {
                    if running { ProgressView().controlSize(.small); Text(L("Harvest running…")).font(.callout) }
                    else { Button(L("Run harvest now")) { model.startHarvest() } }
                    Button(T("Settings", "Ayarlar")) { model.page = "Settings"; model.settingsTab = "Harvest" }
                }
            }.padding(10).frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

// MARK: - Vault

struct VaultView: View {
    @ObservedObject var model: Model
    @State private var query = ""
    @State private var selecting = false
    @State private var selected: Set<String> = []
    @State private var draftFolder = ""
    @State private var confirmAll = false
    var folders: [String] { (model.vault["folders"] as? [[String: Any]] ?? []).map { str($0, "name") }.filter { $0 != "(root)" } }
    var filtered: [NoteItem] {
        let week = Date().timeIntervalSince1970 - 7 * 86400
        let q = query.lowercased().trimmingCharacters(in: .whitespaces)
        let filter = model.vaultFilter
        let prefix = filter.hasPrefix("folder:") ? String(filter.dropFirst(7)) + "/" : ""
        var list = model.items.filter { f in
            switch filter {
            case "mine": return !f.system
            case "system": return f.system
            case "root": return f.folder.isEmpty && !f.system
            case "recent": return f.modified >= week && !f.system
            case "inbox": return f.path.hasPrefix("+/")
            case "drafts": return f.draft && !f.system && (draftFolder.isEmpty || f.top == draftFolder)
            case "excluded": return !f.indexed
            case _ where !prefix.isEmpty: return f.path.hasPrefix(prefix)
            default: return true
            }
        }
        if !q.isEmpty { list = list.filter { $0.haystack.contains(q) } }
        return list.sorted { $0.modified > $1.modified }
    }
    var approvable: [String] { filtered.filter(\.approvable).map(\.path) }
    /// Drafts folder by folder, so a whole group can be approved at once.
    var draftFolders: [(String, Int)] {
        var counts: [String: Int] = [:]
        for f in model.items where f.draft && !f.system { counts[f.top, default: 0] += 1 }
        return counts.sorted { $0.value > $1.value }.map { ($0.key, $0.value) }
    }
    @ViewBuilder var bulkBar: some View {
        if ["drafts", "inbox"].contains(model.vaultFilter) && !model.isReadOnly(model.vaultSource) {
            VStack(alignment: .leading, spacing: 8) {
                if model.vaultFilter == "drafts" && draftFolders.count > 1 {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            chip(T("All", "Hepsi"), draftFolders.reduce(0) { $0 + $1.1 }, "")
                            ForEach(draftFolders, id: \.0) { chip(folderLabel($0.0.isEmpty ? "(root)" : $0.0), $0.1, $0.0) }
                        }
                    }
                }
                if selecting {
                    HStack {
                        Text(T("\(selected.count) selected", "\(selected.count) seçili")).font(.callout)
                        Spacer()
                        Button(T("Select all", "Tümünü seç")) { selected = Set(approvable) }.buttonStyle(.link)
                        Button(T("Approve selected", "Seçilenleri onayla")) { model.approveMany(Array(selected)) { selected = []; selecting = false } }.buttonStyle(.borderedProminent).disabled(selected.isEmpty)
                        Button(T("Cancel", "Vazgeç")) { selected = []; selecting = false }
                    }
                } else if !approvable.isEmpty {
                    HStack {
                        Button(T("Select…", "Seç…")) { selecting = true }
                        Button(T("Approve all \(approvable.count) shown…", "Görünen \(approvable.count) taslağın hepsini onayla…")) { confirmAll = true }
                    }
                    Text(T("Tip: open a draft and use “Approve and next” (⌘↩) to read them in a row.", "İpucu: bir taslağı açıp “Onayla, sonrakine geç” (⌘↩) ile sırayla okuyabilirsiniz.")).font(.caption).foregroundStyle(.secondary)
                }
            }
            .onChange(of: model.vaultFilter) { selecting = false; selected = []; draftFolder = "" }
            .confirmationDialog(T("Approve \(approvable.count) drafts?", "\(approvable.count) taslak onaylansın mı?"), isPresented: $confirmAll) {
                Button(T("Approve all", "Hepsini onayla")) { model.approveMany(approvable) }
            } message: {
                Text(T("Their draft mark is removed; the text does not change. Locked notes and raw records (chat logs, clips) are left as they are. Approve only what you trust without reading.",
                       "Taslak işaretleri kaldırılır; metin değişmez. Kilitli notlar ve ham kayıtlar (sohbet kaydı, kırpıntı) olduğu gibi kalır. Yalnızca okumadan güvendiğiniz taslakları onaylayın."))
            }
        }
    }
    func chip(_ title: String, _ count: Int, _ folder: String) -> some View {
        Button("\(title) \(count)") { draftFolder = folder; selected = [] }
            .buttonStyle(.bordered).controlSize(.small).tint(draftFolder == folder ? .accentColor : .secondary)
    }
    func row(_ f: NoteItem, selected isOpen: Bool) -> some View {
        let path = f.path
        let canPick = selecting && f.approvable
        return Button { if selecting { if canPick { if selected.contains(path) { selected.remove(path) } else { selected.insert(path) } } } else { model.openNote(path) } } label: {
            NoteRow(item: f, selecting: selecting, picked: selected.contains(path), canPick: canPick).equatable()
        }.buttonStyle(.plain).listRowBackground(isOpen && !selecting ? Color.accentColor.opacity(0.18) : Color.clear)
    }
    var body: some View {
        HSplitView {
            VStack(alignment: .leading, spacing: 10) {
                if model.browsableSources.count > 1 {
                    Picker(T("Folder", "Klasör"), selection: Binding(get: { model.vaultSource }, set: { model.switchVault($0) })) {
                        ForEach(model.browsableSources.indices, id: \.self) { i in Text(model.sourceLabel(model.browsableSources[i])).tag(str(model.browsableSources[i], "source_id")) }
                    }
                }
                if model.isGitHub(model.vaultSource) {
                    Label(T("Read-only copy of a GitHub knowledge base. Change it on GitHub.", "GitHub bilgi bankasının salt okunur kopyası. Değişikliği GitHub'da yapın."), systemImage: "lock").font(.caption).foregroundStyle(.secondary)
                } else if model.isTeam(model.vaultSource) {
                    Label(T("Your team's knowledge base: Carry only reads it. Change it in its folder with your assistant, by the team's rules.", "Ekibinizin bilgi bankası: Carry yalnızca okur. Değişikliği asistanınızla o klasörde, ekibin kurallarına göre yapın."), systemImage: "lock").font(.caption).foregroundStyle(.secondary)
                }
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    Text(T("All notes Carry can read. Click one to read it on the right.", "Carry'nin okuyabildiği tüm notlar. Birine tıklayın, sağda okuyun.")).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    InfoButton(text: T("Orange dot: draft, not approved yet.\nCrossed eye: left out of search; Carry does not include it in search results.\nCircular arrows: changed; search picks it up in a moment.\nLock: marked as locked; assistants must not edit it.\nThis box finds notes by name; to search inside notes use “Search notes”.",
                                       "Turuncu nokta: taslak, henüz onaylanmadı.\nÇizili göz: aramaya dahil değil; Carry arama sonuçlarına eklemez.\nDönen oklar: değişti; arama birazdan günceller.\nKilit: kilitli işaretli; asistanlar düzenlememeli.\nBu kutu notları adıyla bulur; notların içinde aramak için “Notlarda ara”yı kullanın."))
                }
                HStack {
                    TextField(T("Find by name, folder or summary", "Ada, klasöre ya da özete göre bul"), text: $query).textFieldStyle(.roundedBorder)
                    if !model.isReadOnly(model.vaultSource) {
                        Button { model.showNewNote = true } label: { Label(T("New note", "Yeni not"), systemImage: "square.and.pencil") }
                    }
                }
                VStack(alignment: .leading, spacing: 8) {
                    Picker(L("Show"), selection: $model.vaultFilter) {
                        Text(T("My notes", "Kendi notlarım")).tag("mine"); Text(T("Changed this week", "Bu hafta değişenler")).tag("recent"); Text(T("Inbox", "Gelen kutusu")).tag("inbox")
                        Text(T("Drafts", "Taslaklar")).tag("drafts"); Text(T("Left out of search", "Aramaya dahil olmayanlar")).tag("excluded")
                        Text(T("Setup files and templates", "Kurulum dosyaları ve şablonlar")).tag("system"); Text(T("Everything", "Hepsi")).tag("all")
                        Divider()
                        Text(T("Main folder", "Ana klasör")).tag("root")
                        ForEach(folders, id: \.self) { Text(T("Folder: ", "Klasör: ") + folderLabel($0)).tag("folder:" + $0) }
                    }.labelsHidden().fixedSize().frame(maxWidth: .infinity, alignment: .leading)
                }
                if model.vaultFilter == "drafts" || model.vaultFilter == "inbox" {
                    Button { model.page = "Review" } label: {
                        Label(T("To approve drafts, open Review", "Taslakları onaylamak için İncele'yi açın"), systemImage: "checkmark.circle")
                    }.buttonStyle(.link)
                }
                let rows = filtered
                let shown = Array(rows.prefix(3000))
                Text(rows.count > shown.count ? L("Showing %d of %d notes. Narrow the filter to see the rest.", shown.count, rows.count) : L("%d notes", rows.count)).font(.caption).foregroundStyle(.secondary)
                if model.vault["truncated"] as? Bool == true { Text(L("This vault has more files than Carry lists (20,000).")).font(.caption).foregroundStyle(.orange) }
                if rows.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(model.vaultFilter == "inbox" ? T("The Inbox is empty. New session recaps will show up here.", "Gelen kutusu boş. Yeni oturum özetleri burada görünecek.")
                             : T("No notes match this filter.", "Bu filtreye uyan not yok.")).foregroundStyle(.secondary)
                        if model.vaultFilter != "mine" || !query.isEmpty { Button(T("Clear filter", "Filtreyi temizle")) { model.vaultFilter = "mine"; query = "" }.buttonStyle(.link) }
                        if model.ownNotes == 0 { Button(T("Write my first note", "İlk notumu yaz")) { model.showNewNote = true } }
                    }.padding(.top, 10)
                    Spacer()
                }
                ScrollViewReader { proxy in
                    let open = str(model.note, "path", "")
                    List {
                        ForEach(shown) { f in row(f, selected: open == f.path).id(f.path) }
                    }.listStyle(.inset)
                    .onChange(of: str(model.note, "path", "")) { if !str(model.note, "path", "").isEmpty { withAnimation { proxy.scrollTo(str(model.note, "path", "")) } } }
                }
            }.padding(16).frame(minWidth: 270, idealWidth: 320, maxWidth: 440)
            NoteView(model: model).frame(minWidth: 380, idealWidth: 480, maxWidth: .infinity)
        }
    }
}

/// One row of the Notes list. Equatable, so a redraw of the page skips rows whose note did not change.
struct NoteRow: View, Equatable {
    let item: NoteItem, selecting: Bool, picked: Bool, canPick: Bool
    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            if selecting {
                Image(systemName: picked ? "checkmark.square.fill" : "square").foregroundStyle(canPick ? Color.accentColor : .secondary.opacity(0.4))
            }
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    if item.draft { Circle().fill(Color.orange).frame(width: 6, height: 6).help(L("Draft")) }
                    Text(item.title).fontWeight(.medium).lineLimit(2).fixedSize(horizontal: false, vertical: true)
                    if item.indexState == "excluded" { Image(systemName: "eye.slash").font(.caption2).foregroundStyle(.secondary).help(L("Not indexed: excluded from search")) }
                    if item.indexState == "pending" { Image(systemName: "clock.arrow.circlepath").font(.caption2).foregroundStyle(.orange).help(L("Waiting to be indexed")) }
                    if item.locked { Image(systemName: "lock").font(.caption2).foregroundStyle(.secondary) }
                }
                HStack {
                    Text(folderLabel(item.folder.isEmpty ? "(root)" : item.folder)).lineLimit(1)
                    Spacer()
                    Text(ago(item.modified))
                }.font(.caption).foregroundStyle(.secondary)
            }
        }.padding(.vertical, 3).contentShape(Rectangle())
    }
}

struct NoteView: View {
    @ObservedObject var model: Model
    /// On the Meetings page a meeting shows only what is said in it, to copy or share.
    var meetings = false
    @State private var confirmTrash = false
    /// What can be done with the note's file, as buttons under a note or items of a recap's menu.
    @ViewBuilder func fileButtons(_ absolute: String, readOnly: Bool) -> some View {
        if !readOnly {
            if obsidianInstalled { Button(L("Open in Obsidian"), systemImage: "arrow.up.forward.app") { if let u = obsidianURL(absolute) { NSWorkspace.shared.open(u) } } }
            Button(T("Open in default app", "Varsayılan uygulamada aç"), systemImage: "square.and.pencil") { NSWorkspace.shared.open(URL(fileURLWithPath: absolute)) }
        }
        Button(L("Show in Finder"), systemImage: "folder") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: absolute)]) }
        Button(L("Copy path"), systemImage: "doc.on.doc") { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(absolute, forType: .string) }
    }
    var body: some View {
        let note = model.note
        if note.isEmpty {
            VStack(spacing: 10) {
                Image(systemName: "doc.text.magnifyingglass").font(.system(size: 40)).foregroundStyle(.secondary)
                Text(T("Pick a note on the left to read it here.", "Okumak için soldan bir not seçin.")).foregroundStyle(.secondary)
                Text(T("Blue links open the linked note. To change a note, use “Open in editor” or Obsidian; Carry notices the change by itself.",
                       "Mavi bağlantılar ilgili notu açar. Bir notu değiştirmek için “Editörde aç”ı ya da Obsidian'ı kullanın; Carry değişikliği kendisi fark eder.")).font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center).frame(maxWidth: 360)
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            let front = note["frontmatter"] as? [String: Any] ?? [:]
            let absolute = str(note, "absolute", "")
            let plain = meetings && str(front, "type") == "meeting"
            let listed = model.item(str(note, "path"))
            let inQueue = listed?.review == true
            let readOnly = model.isReadOnly(model.noteSource)
            // A recap that waits is a list of questions: its file's path, labels and details stay in the menu.
            let asking = inQueue && listed?.digest == true && !readOnly
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    HStack(spacing: 4) {
                        Button { model.goBack() } label: { Image(systemName: "chevron.left") }.disabled(!model.canGoBack).help(L("Back")).keyboardShortcut("[", modifiers: .command)
                        Button { model.goForward() } label: { Image(systemName: "chevron.right") }.disabled(!model.canGoForward).help(L("Forward")).keyboardShortcut("]", modifiers: .command)
                        Spacer()
                        if asking {
                            Menu { fileButtons(absolute, readOnly: readOnly) } label: { Image(systemName: "ellipsis.circle") }
                                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().help(T("The file", "Dosya"))
                        }
                        Button { model.closeNote() } label: { Image(systemName: "xmark") }.help(L("Close note")).keyboardShortcut(.cancelAction)
                    }.buttonStyle(.borderless)
                    Text(displayTitle(note)).font(.title.bold()).textSelection(.enabled)
                    if !plain && !asking { Text(str(note, "path")).font(.caption.monospaced()).foregroundStyle(.secondary).textSelection(.enabled) }
                    // OKF v0.2: `status` is the lifecycle (draft, stable, deprecated); an effort's intensity has its own key.
                    let okfView = note["okf"] as? [String: Any] ?? [:]
                    let isDraft = okfView["status"] as? String == "draft" || front["draft"] as? Bool == true
                    if !plain && !asking { FlowLayout(spacing: 6) {
                        if let t = front["type"] as? String { Badge(text: metaValue(t), color: .accentColor) }
                        if let s = okfView["intensity"] as? String { Badge(text: metaValue(s)) }
                        if isDraft { Badge(text: L("draft"), color: .orange) }
                        if okfView["status"] as? String == "deprecated" { Badge(text: T("deprecated", "eskimiş"), color: .gray) }
                        if okfView["stale"] as? Bool == true { Badge(text: T("stale", "güncelliğini yitirmiş"), color: .gray) }
                        if front["lock"] as? Bool == true { Badge(text: L("locked"), color: .red) }
                        if let s = front["sensitivity"] as? String { Badge(text: T("Privacy label: ", "Gizlilik etiketi: ") + metaValue(s), color: .purple) }
                        switch str(note, "index_state") {
                        case "excluded": Button { model.page = "Settings"; model.settingsTab = "Sources" } label: { Badge(text: L("not indexed")) }.buttonStyle(.plain).help(T("This file or folder is left out of search. Click to change what is searched.", "Bu dosya ya da klasör aramanın dışında bırakılmış. Aranacakları değiştirmek için tıklayın."))
                        case "pending": Badge(text: L("waiting to be indexed"), color: .orange)
                        default: Badge(text: L("indexed"), color: .green)
                        }
                        Text(L("modified ") + ago(num(note, "modified"))).font(.caption).foregroundStyle(.secondary)
                    } }
                    if let summary = (front["description"] as? String) ?? (front["summary"] as? String), !isDigestCount(summary) { Text(summary).italic().foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true).textSelection(.enabled) }
                    if readOnly {
                        EmptyView()
                    } else if inQueue && listed?.digest == true {
                        // An undo puts the recap's file back: its questions are read again.
                        DigestItemsView(model: model, path: str(note, "path"), meeting: str(front, "provenance", "") == "meeting").id("\(str(note, "path"))#\(model.digestEpoch)")
                    } else if isDraft && front["lock"] as? Bool != true {
                        VStack(alignment: .leading, spacing: 10) {
                            Label(inQueue ? T("Draft: read it, and approve it if it is right.", "Taslak: okuyun, doğruysa onaylayın.")
                                          : T("Written by an assistant, not checked by you. It is already searchable; approve it once you have checked it.", "Bir asistan yazdı, siz kontrol etmediniz. Zaten aranabilir; kontrol ettiğinizde onaylayın."),
                                  systemImage: "checkmark.seal").foregroundStyle(inQueue ? .orange : .secondary).fontWeight(.medium)
                            FlowLayout(spacing: 8) {
                                Button(T("Approve and next", "Onayla, sonrakine geç")) {
                                    let current = str(note, "path"), next = model.nextDraft(after: current)
                                    model.run("note_approve", ["path": current, "source_id": model.noteSource]) { _ in
                                        model.loadVault()
                                        if let next { model.openNote(next) } else { model.reloadNote() }
                                        model.notice = next == nil ? T("Approved. That was the last draft.", "Onaylandı. Bu son taslaktı.") : T("Approved. Showing the next draft.", "Onaylandı. Sıradaki taslak gösteriliyor.")
                                    }
                                }.buttonStyle(.borderedProminent).keyboardShortcut(.return, modifiers: .command).help("⌘↩")
                                Button(T("Approve", "Onayla")) {
                                    model.run("note_approve", ["path": str(note, "path"), "source_id": model.noteSource]) { _ in
                                        model.reloadNote(); model.loadVault(); model.notice = T("Approved. The note is no longer a draft.", "Onaylandı. Not artık taslak değil.")
                                    }
                                }
                                Button(T("Skip", "Atla")) { if let next = model.nextDraft(after: str(note, "path")) { model.openNote(next) } }
                                Button(T("Move to Trash…", "Çöp kutusuna taşı…"), role: .destructive) { confirmTrash = true }
                            }
                        }.padding(12).background(Color.orange.opacity(0.08)).clipShape(RoundedRectangle(cornerRadius: 10))
                    }
                    if plain {
                        let text = meetingText(note)
                        HStack {
                            Button(T("Copy", "Kopyala"), systemImage: "doc.on.doc") {
                                NSPasteboard.general.clearContents(); NSPasteboard.general.setString(text, forType: .string)
                                model.notice = T("Copied: the summary and minutes, without the transcript.", "Kopyalandı: özet ve tutanak, transkript hariç.")
                            }
                            ShareLink(item: text, subject: Text(displayTitle(note))) { Label(T("Share", "Paylaş"), systemImage: "square.and.arrow.up") }
                        }.controlSize(.small)
                    } else if !asking { FlowLayout { fileButtons(absolute, readOnly: readOnly) }.controlSize(.small) }
                    if !front.isEmpty && !plain && !asking {
                        DisclosureGroup(T("Note details (\(front.count))", "Not bilgileri (\(front.count))")) {
                            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 14, verticalSpacing: 6) {
                                ForEach(front.keys.sorted(), id: \.self) { key in
                                    GridRow {
                                        Text(key).font(.callout).foregroundStyle(.secondary)
                                        Text(inline(value(front[key]))).font(.callout).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                                    }
                                }
                            }.padding(.top, 6).frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    Divider()
                    // The items above are the digest; its text repeats them, so it stays folded.
                    if inQueue && listed?.digest == true {
                        DisclosureGroup(T("Full text of the draft", "Taslağın tam metni")) { MarkdownText(doc: model.noteDoc).padding(.top, 6) }
                    } else {
                        MarkdownText(doc: model.noteDoc)
                    }
                    let backlinks = model.backlinks
                    let links = note["links"] as? [String] ?? []
                    if !backlinks.isEmpty || !links.isEmpty { Divider().padding(.top, 10) }
                    if !backlinks.isEmpty {
                        GroupBox(T("Notes that link here (\(backlinks.count))", "Bu nota bağlantı veren notlar (\(backlinks.count))")) {
                            VStack(alignment: .leading, spacing: 4) { ForEach(backlinks, id: \.self) { p in Button(p) { model.openNote(p, source: model.noteSource) }.buttonStyle(.link) } }.padding(6).frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    if !links.isEmpty {
                        GroupBox(T("Notes this one links to (\(links.count))", "Bu notun bağlantı verdiği notlar (\(links.count))")) {
                            VStack(alignment: .leading, spacing: 4) { ForEach(links, id: \.self) { l in Button(l) { model.followLink(l) }.buttonStyle(.link) } }.padding(6).frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }.padding(28).frame(maxWidth: 860, alignment: .leading).frame(maxWidth: .infinity, alignment: .leading)
            }.id(str(note, "path"))
            .confirmationDialog(T("Move this draft to the Trash?", "Bu taslak çöp kutusuna taşınsın mı?"), isPresented: $confirmTrash) {
                Button(T("Move to Trash", "Çöp kutusuna taşı"), role: .destructive) {
                    NSWorkspace.shared.recycle([URL(fileURLWithPath: absolute)]) { _, error in
                        DispatchQueue.main.async {
                            if let error { model.error = error.localizedDescription } else { model.closeNote(); model.loadVault(); model.notice = T("Moved to the Trash. You can put it back from the Trash in Finder.", "Çöp kutusuna taşındı. Finder'daki Çöp Sepeti'nden geri alabilirsiniz.") }
                        }
                    }
                }
            } message: { Text(T("You can restore it from the Trash in Finder.", "Finder'daki Çöp Sepeti'nden geri alabilirsiniz.")) }
            .environment(\.openURL, OpenURLAction { url in
                if url.scheme == "carry-note" {
                    model.followLink(url.absoluteString.dropFirst("carry-note:".count).removingPercentEncoding ?? "")
                    return .handled
                }
                // A plain Markdown link to another note, relative to this one (GitHub knowledge bases).
                if url.scheme == nil, let target = url.relativeString.removingPercentEncoding?.components(separatedBy: "#").first,
                   target.lowercased().hasSuffix(".md") {
                    model.followLink(target)
                    return .handled
                }
                return .systemAction
            })
        }
    }
    func value(_ v: Any?) -> String {
        if let list = v as? [Any] { return list.map { String(describing: $0) }.joined(separator: ", ") }
        if let v, !(v is NSNull) { return String(describing: v) }
        return "—"
    }
}

// MARK: - Settings

struct SettingsView: View {
    @ObservedObject var model: Model
    let tabs = ["General", "Trello", "Sources", "Clients", "Harvest", "Search"]
    var body: some View {
        VStack(spacing: 0) {
            Picker(L("Settings"), selection: $model.settingsTab) { ForEach(tabs, id: \.self) { Text(tabName($0)).tag($0) } }
                .pickerStyle(.segmented).labelsHidden().frame(maxWidth: 680).padding(.top, 18).padding(.bottom, 4)
            ZStack {
                // Search stays alive while hidden so unsaved edits survive a tab switch.
                SearchSettings(model: model).opacity(model.settingsTab == "Search" ? 1 : 0).allowsHitTesting(model.settingsTab == "Search")
                switch model.settingsTab {
                case "Sources": Sources(model: model)
                case "Harvest": HarvestSettings(model: model)
                case "Clients": Connections(model: model)
                case "General": GeneralSettings(model: model)
                case "Trello": ScrollView {
                    VStack(alignment: .leading, spacing: 20) {
                        PageIntro(icon: "square.stack", title: "Trello", text: T("Your Trello connection, and which of your cards Home shows.", "Trello bağlantınız ve ana sayfanın hangi kartlarınızı gösterdiği."))
                        TrelloSettings(model: model)
                    }.padding(30).frame(maxWidth: .infinity, alignment: .leading)
                }
                default: EmptyView()
                }
            }
        }.disabled(model.snapshot.isEmpty)
    }
}

struct SearchSettings: View {
    @ObservedObject var model: Model
    @State private var preset = ""
    @State private var topK = 8
    @State private var maxChars = 10000
    @State private var perDocument = 2
    var retrieval: [String: Any] { model.settings["retrieval"] as? [String: Any] ?? [:] }
    /// Only the fields the user changed.
    var changes: [String: Any] {
        var out: [String: Any] = [:]
        if Int(num(retrieval, "top_k")) != topK { out["top_k"] = topK }
        if Int(num(retrieval, "max_chars")) != maxChars { out["max_chars"] = maxChars }
        if Int(num(retrieval, "max_per_document")) != perDocument { out["max_per_document"] = perDocument }
        return out
    }
    var dirty: Bool {
        Int(num(retrieval, "top_k")) != topK || Int(num(retrieval, "max_chars")) != maxChars || Int(num(retrieval, "max_per_document")) != perDocument
    }
    func load() {
        preset = str(model.settings, "preset", "keyword_assistant")
        topK = Int(num(retrieval, "top_k", 8)); maxChars = Int(num(retrieval, "max_chars", 10000)); perDocument = Int(num(retrieval, "max_per_document", 2))
    }
    /// The two answers (how to find, who checks) make up the preset.
    var finder: String {
        get { ["semantic_assistant", "accurate_multilingual"].contains(preset) ? "semantic" : "keyword" }
        nonmutating set { preset = Self.preset(finder: newValue, checker: checker) }
    }
    var checker: String {
        get { preset == "accurate_multilingual" ? "local" : "assistant" }
        nonmutating set { preset = Self.preset(finder: finder, checker: newValue) }
    }
    /// The check is the owner's own assistant; the local reranker stays visible only where already in use.
    var legacyChecker: Bool {
        str(model.settings, "preset", "") == "accurate_multilingual"
    }
    static func preset(finder: String, checker: String) -> String {
        switch (finder, checker) {
        case (_, "local"): return "accurate_multilingual"
        case ("semantic", _): return "semantic_assistant"
        default: return "keyword_assistant"
        }
    }
    func option(isOn: Bool, title: String, uses: [String], short: String, long: String, badge: String?, pick: @escaping () -> Void) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Button(action: pick) {
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: isOn ? "largecircle.fill.circle" : "circle").foregroundStyle(isOn ? Color.accentColor : .secondary).font(.title3)
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 6) { Text(title).font(.headline); if let badge { Badge(text: badge, color: .accentColor) } }
                        Text(short).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        FlowLayout(spacing: 4) { Text(T("Uses:", "Kullanır:")).font(.caption).foregroundStyle(.secondary); ForEach(uses, id: \.self) { Badge(text: $0) } }
                    }
                    Spacer(minLength: 0)
                }.contentShape(Rectangle())
            }.buttonStyle(.plain)
            InfoButton(text: long).font(.title3).padding(.top, 2)
        }
    }
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                PageIntro(icon: "magnifyingglass", title: T("Search and index", "Arama ve indeks"),
                          text: T("How Carry finds the right notes when your assistant asks. For this it keeps an index of your notes: it follows your changes by itself and can always be rebuilt; your notes never change.",
                                  "Asistanınız sorduğunda Carry'nin doğru notları nasıl bulduğu. Bunun için notlarınızdan bir indeks tutar: değişikliklerinizi kendisi izler, her zaman yeniden oluşturulabilir; notlarınız hiç değişmez."))
                GroupBox(T("How should Carry search?", "Carry nasıl arasın?")) {
                    VStack(alignment: .leading, spacing: 16) {
                        Text(legacyChecker ? T("1. How should it find notes?", "1. Notları nasıl bulsun?") : T("How should it find notes?", "Notları nasıl bulsun?")).font(.headline)
                        option(isOn: finder == "semantic", title: T("By meaning", "Anlamına göre"), uses: [T("built-in model", "yerleşik model")],
                               short: T("Also finds notes written with other words (“meeting” finds “call”).", "Başka kelimelerle yazılmış notları da bulur (“toplantı” diye sorunca “görüşme”yi de)."),
                               long: T("A small language model (embeddinggemma) runs inside Carry, on the Mac's GPU: a one-time 330 MB download, about 1 GB of memory while searching, released when idle. Ollama is not needed. Your notes never leave the Mac for this step.",
                                       "Küçük bir dil modeli (embeddinggemma) Carry'nin içinde, Mac'in GPU'sunda çalışır: bir kerelik 330 MB indirme, arama sırasında yaklaşık 1 GB bellek, boştayken bellekten çıkar. Ollama gerekmez. Bu adımda notlarınız Mac'ten çıkmaz."),
                               badge: T("recommended", "önerilen")) { finder = "semantic" }
                        option(isOn: finder == "keyword", title: T("By words", "Kelimelerine göre"), uses: [T("built in", "yerleşik")],
                               short: T("Finds notes that contain the words of the question. Nothing to install.", "Sorudaki kelimeleri içeren notları bulur. Kurulacak bir şey yok."),
                               long: T("Built into Carry, nothing runs in the background. Misses notes that say the same thing in completely different words.",
                                       "Carry'nin içinde yerleşik; arka planda bir şey çalışmaz. Aynı şeyi tamamen başka kelimelerle anlatan notları kaçırabilir."),
                               badge: nil) { finder = "keyword"; if checker == "local" { checker = "assistant" } }
                        if !legacyChecker {
                            Text(T("Your assistant then keeps only the passages that really answer the question.", "Ardından asistanınız yalnızca soruyu gerçekten yanıtlayan parçaları tutar.")).font(.caption).foregroundStyle(.secondary)
                        }
                        if legacyChecker {
                        Divider()
                        Text(T("2. Who checks the results?", "2. Sonuçları kim kontrol etsin?")).font(.headline)
                        Text(T("The check keeps only passages that really answer the question, so your assistant is not misled.", "Kontrol, yalnızca soruyu gerçekten yanıtlayan parçaları tutar; böylece asistanınız yanılmaz.")).font(.caption).foregroundStyle(.secondary)
                        option(isOn: checker == "assistant", title: T("My own assistant (Claude or GPT)", "Kendi asistanım (Claude ya da GPT)"), uses: ["Claude Code: Claude Sonnet", "Codex: GPT"],
                               short: T("No extra service or key: the assistant you already use sorts the results.", "Ek hizmet ya da anahtar yok: zaten kullandığınız asistan sonuçları ayıklar."),
                               long: T("Carry hands the assistant a few more passages and it decides which ones matter. In Claude Code a Claude model (Sonnet) does this in a helper step; in Codex, Codex's own GPT model does it. It runs on your existing subscription, with nothing extra leaving your Mac beyond what already goes to that assistant. A little slower and it uses a few more tokens per question. After a chat, the same assistant compares its drafts with your notes (already recorded or a real conflict).",
                                       "Carry asistana biraz daha fazla parça verir; hangilerinin önemli olduğuna asistan karar verir. Claude Code'da bunu yardımcı bir adımda bir Claude modeli (Sonnet) yapar; Codex'te Codex'in kendi GPT modeli yapar. Mevcut aboneliğinizle çalışır; o asistana zaten gidenin ötesinde Mac'inizden ek bir şey çıkmaz. Biraz daha yavaştır ve soru başına biraz daha fazla token harcar. Sohbetten sonra taslakları notlarınızla da aynı asistan karşılaştırır (zaten kayıtlı mı, gerçek bir çelişki mi)."),
                               badge: T("recommended", "önerilen")) { checker = "assistant" }
                        option(isOn: checker == "local", title: T("A large model on this Mac", "Bu Mac'te büyük bir model"), uses: [T("2 GB local model", "2 GB yerel model")],
                               short: T("Nothing goes online for the check. Heavy: for Macs with 16 GB memory or more; needs “By meaning”.", "Kontrol için hiçbir şey çevrimiçine gitmez. Ağır: 16 GB ve üzeri belleği olan Mac'ler için; “Anlamına göre” ile çalışır."),
                               long: T("A 2 GB relevance model (BGE reranker) runs on this Mac. It needs about 3 GB of free memory while searching and the first search after a pause is slow. On 8 GB Macs it can freeze the computer, so it is not recommended there.",
                                       "2 GB'lık bir alaka modeli (BGE reranker) bu Mac'te çalışır. Arama sırasında yaklaşık 3 GB boş bellek ister; bir aradan sonraki ilk arama yavaştır. 8 GB'lık Mac'lerde bilgisayarı dondurabildiği için önerilmez."),
                               badge: nil) { checker = "local"; finder = "semantic" }
                        }
                        Divider()
                        FlowLayout(spacing: 8) {
                            Text(T("Your choice:", "Seçiminiz:")).fontWeight(.medium)
                            Text(presetLabel(preset))
                            if preset == str(model.settings, "preset", "") { Badge(text: T("in use", "kullanılıyor"), color: .green) }
                        }
                        if preset != str(model.settings, "preset", "") {
                            FlowLayout {
                                Button(T("Use this", "Bunu kullan")) {
                                    model.run("model_setup", ["model": preset]) { model.job = $0; model.notice = $0["started"] as? Bool == false ? busyNotice : L("Switching search mode. Semantic modes download a model and rebuild the index; you can keep using Carry.") }
                                }.buttonStyle(.borderedProminent)
                                Button(T("Cancel", "Vazgeç")) { load() }
                            }
                        }
                    }.padding(12).frame(maxWidth: .infinity, alignment: .leading)
                }
                IndexSettings(model: model)
                DisclosureGroup(T("Advanced", "Gelişmiş")) {
                    VStack(alignment: .leading, spacing: 16) {
                        GroupBox(L("Results handed to your assistant")) {
                            VStack(alignment: .leading, spacing: 10) {
                                Stepper(L("Passages per search: %d", topK), value: $topK, in: 1...40)
                                Stepper(T("Most text sent to the assistant: \(maxChars) characters", "Asistana gönderilecek en fazla metin: \(maxChars) karakter"), value: $maxChars, in: 1000...60000, step: 1000)
                                Stepper(L("Passages from one note: %d", perDocument), value: $perDocument, in: 1...10)
                            }.padding(12).frame(maxWidth: .infinity, alignment: .leading)
                        }
                        IndexSettings(model: model, advanced: true)
                    }.padding(.top, 8)
                }
            }.padding(30).frame(maxWidth: .infinity, alignment: .leading)
        }.safeAreaInset(edge: .bottom) {
            if dirty {
                HStack {
                    Image(systemName: "exclamationmark.circle").foregroundStyle(.orange)
                    Text(L("Unsaved changes"))
                    Spacer()
                    Button(L("Discard")) { load() }
                    Button(L("Save changes")) { model.run("settings_update", ["retrieval": changes]) { model.settings = $0; model.notice = L("Search settings saved. They apply to the next search.") } }.buttonStyle(.borderedProminent).keyboardShortcut("s", modifiers: .command)
                }.padding(14).background(.bar)
            }
        }.onAppear(perform: load).onChange(of: pretty(model.settings["retrieval"] ?? [:]) + str(model.settings, "preset")) { load() }
    }
}

/// Prompt capture, per assistant, on the Assistants tab: whether it records, the last record, pause or resume.
/// Turning it on needs a project folder and a writable source, so that stays with the connection form below it.
struct PromptCapture: View {
    @ObservedObject var model: Model
    static let iso: ISO8601DateFormatter = { let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]; return f }()
    func stateText(_ state: String) -> String {
        switch state {
        case "captured", "duplicate", "harness_event": return T("Recording your messages.", "Mesajlarınızı kaydediyor.")
        case "paused": return T("Paused.", "Duraklatıldı.")
        case "no_receipt": return T("Set up; nothing recorded yet. Restart the assistant and send a message in the project.", "Kuruldu; henüz kayıt yok. Asistanı yeniden başlatıp projede bir mesaj gönderin.")
        case "unsupported_version": return T("The assistant is too old: Claude Code 2.1.196 or Codex CLI 0.153.4 or newer is needed.", "Asistanınızın sürümü eski: Claude Code 2.1.196 ya da Codex CLI 0.153.4 veya üstü gerekir.")
        case "hooks_disabled": return T("Hooks are turned off in this assistant. Turn them on, then set it up again.", "Bu asistanda kancalar kapalı. Açıp yeniden kurun.")
        case "client_unavailable": return T("The assistant was not found on this Mac.", "Asistan bu Mac'te bulunamadı.")
        default: return T("The last message was not recorded (\(state)).", "Son mesaj kaydedilemedi (\(state)).")
        }
    }
    var body: some View {
        Text(T("Prompt capture", "Mesaj kaydı")).font(.title3.bold()).padding(.top, 8)
        Text(T("Optional. Records your own messages in a project word for word (replies and tool output are left out, secrets masked as best as possible); each one becomes an unaccepted draft under the writable source.",
               "İsteğe bağlı. Bir projedeki kendi mesajlarınızı kelimesi kelimesine kaydeder (yanıtlar ve araç çıktıları alınmaz, gizli bilgiler elden geldiğince maskelenir); her biri yazılabilir klasörde onaylanmamış bir taslak olur."))
            .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        ForEach(model.adapters.indices, id: \.self) { i in
            let adapter = model.adapters[i]
            let state = str(adapter, "state", "")
            GroupBox(str(adapter, "client") == "claude" ? "Claude Code" : "Codex") {
                VStack(alignment: .leading, spacing: 10) {
                    Text(stateText(state)).fixedSize(horizontal: false, vertical: true)
                    if let receipt = adapter["receipt"] as? [String: Any] {
                        if let at = Self.iso.date(from: str(receipt, "last_success_at", "")) {
                            Text(T("Last recorded: ", "Son kayıt: ") + at.formatted(date: .abbreviated, time: .shortened)).font(.caption).foregroundStyle(.secondary)
                        }
                        if let sid = receipt["source_id"] as? String, let path = receipt["event_path"] as? String {
                            Button(T("Open the last record", "Son kaydı aç")) { model.openSource(sid, path) }
                        }
                    }
                    Button(state == "paused" ? T("Resume", "Sürdür") : T("Pause", "Duraklat")) {
                        model.run("pause", ["client": str(adapter, "client"), "paused": state != "paused"]) { _ in model.refresh() }
                    }
                }.padding(12).frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        Button(model.adapters.isEmpty ? T("Set up prompt capture for a project…", "Bir proje için mesaj kaydını kur…") : T("Set it up for another project…", "Başka bir proje için kur…")) {
            model.connectionFormOpen = true
        }
    }
}

/// The search index, on the Search and index tab: its state and rebuild, or (advanced) how it keeps up and the checks.
struct IndexSettings: View {
    @ObservedObject var model: Model
    var advanced = false
    @State private var autoRefresh = true
    @State private var refreshSeconds = 60
    @State private var githubSeconds = 300
    var retrieval: [String: Any] { model.settings["retrieval"] as? [String: Any] ?? [:] }
    var index: [String: Any] { model.snapshot["index"] as? [String: Any] ?? [:] }
    var build: [String: Any] { index["last_build"] as? [String: Any] ?? [:] }
    var embedding: [String: Any] { model.snapshot["embedding"] as? [String: Any] ?? [:] }
    var changes: [String: Any] {
        var out: [String: Any] = [:]
        if (retrieval["auto_refresh"] as? Bool ?? true) != autoRefresh { out["auto_refresh"] = autoRefresh }
        if Int(num(retrieval, "refresh_seconds")) != refreshSeconds { out["refresh_seconds"] = refreshSeconds }
        if Int(num(retrieval, "github_sync_seconds")) != githubSeconds { out["github_sync_seconds"] = githubSeconds }
        return out
    }
    func load() {
        autoRefresh = retrieval["auto_refresh"] as? Bool ?? true
        refreshSeconds = Int(num(retrieval, "refresh_seconds", 60)); githubSeconds = Int(num(retrieval, "github_sync_seconds", 300))
    }
    func stateText(_ state: String) -> String {
        switch state {
        case "fresh": return T("Up to date", "Güncel")
        case "stale": return T("Catching up with recent changes", "Son değişiklikleri işliyor")
        case "missing": return T("Not built yet", "Henüz hazırlanmadı")
        default: return state
        }
    }
    func count(_ value: [String: Any], _ key: String) -> String { String(Int(num(value, key))) }
    @ViewBuilder var status: some View {
        GroupBox(T("Index", "İndeks")) {
            VStack(alignment: .leading, spacing: 8) {
                LabeledContent(T("State", "Durum"), value: stateText(str(index, "state", "")))
                LabeledContent(T("Notes indexed", "İndekslenen not"), value: count(index, "indexed_files") + " / " + count(index, "corpus_files"))
                if num(build, "chunks") > 0 { LabeledContent(T("Passages", "Parça"), value: count(build, "chunks")) }
                if num(index, "changed_files") > 0 { LabeledContent(T("Waiting to be indexed", "İndekslenmeyi bekleyen"), value: count(index, "changed_files")) }
                if num(build, "at") > 0 { LabeledContent(T("Last updated", "Son güncelleme"), value: ago(num(build, "at"))) }
                LabeledContent(T("Search by meaning", "Anlama göre arama"), value: str(embedding, "name") + " · " + str(embedding, "model"))
                Button(T("Rebuild the index", "İndeksi yeniden oluştur")) { model.run("index") { model.job = $0; model.notice = L("Rebuilding the index in the background.") } }
            }.padding(12).frame(maxWidth: .infinity, alignment: .leading)
        }
    }
    @ViewBuilder var freshness: some View {
        GroupBox(L("Keeping the index fresh")) {
            VStack(alignment: .leading, spacing: 10) {
                Toggle(L("Re-index automatically when notes change"), isOn: $autoRefresh)
                Stepper(L("Check for changes every %d s", refreshSeconds), value: $refreshSeconds, in: 10...3600, step: 10).disabled(!autoRefresh)
                Stepper(L("Sync GitHub sources every %d min", githubSeconds / 60), value: $githubSeconds, in: 60...86400, step: 60)
                if !changes.isEmpty {
                    HStack {
                        Button(L("Discard")) { load() }
                        Button(L("Save changes")) { model.run("settings_update", ["retrieval": changes]) { model.settings = $0; model.notice = T("Index settings saved.", "İndeks ayarları kaydedildi.") } }.buttonStyle(.borderedProminent)
                    }
                }
            }.padding(12).frame(maxWidth: .infinity, alignment: .leading)
        }
    }
    @ViewBuilder var checks: some View {
        GroupBox(T("What is left out", "Dışarıda bırakılanlar")) {
            VStack(alignment: .leading, spacing: 8) {
                Text(T("Each note folder decides which of its folders and files stay out of search.", "Her not klasörü, kendi içindeki hangi klasör ve dosyaların aramaya girmeyeceğine kendisi karar verir."))
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Button(T("Change it on the Note folders tab", "Not klasörleri sekmesinde değiştir")) { model.settingsTab = "Sources" }.buttonStyle(.link)
            }.padding(12).frame(maxWidth: .infinity, alignment: .leading)
        }
        GroupBox(T("Checks", "Kontroller")) {
            VStack(alignment: .leading, spacing: 10) {
                LabeledContent(T("Search service test", "Arama hizmeti testi"), value: L(model.localTest))
                FlowLayout {
                    Button(T("Check Carry's search service", "Carry arama hizmetini kontrol et")) { model.run("connection_test") { model.localTest = str($0,"mcp_local_test"); model.refresh() } }
                    Button(T("Check the search-by-meaning model", "Anlamına göre arama modelini kontrol et")) { model.run("snapshot", ["probe": true]) { model.snapshot = $0 } }
                }
                Text(T("This checks only Carry's own search service. Whether an assistant may use it is checked by that assistant.", "Bu yalnızca Carry'nin kendi arama hizmetini kontrol eder. Bir asistanın onu kullanıp kullanamadığını o asistan kendisi denetler.")).font(.caption).foregroundStyle(.secondary)
            }.padding(12).frame(maxWidth: .infinity, alignment: .leading)
        }
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if advanced { freshness; checks } else { status }
        }.onAppear(perform: load).onChange(of: pretty(retrieval)) { load() }
    }
}

struct HarvestSettings: View {
    @ObservedObject var model: Model
    @State private var enabled = false
    @State private var time = Calendar.current.date(bySettingHour: 21, minute: 30, second: 0, of: Date())!
    @State private var confirmReplace = false
    var schedule: [String: Any] { model.settings["schedule"] as? [String: Any] ?? [:] }
    var foreign: Bool { schedule["installed"] as? Bool == true && schedule["this_workspace"] as? Bool == false }
    func load() {
        enabled = schedule["installed"] as? Bool == true && !foreign
        if enabled { time = Calendar.current.date(bySettingHour: Int(num(schedule, "hour", 21)), minute: Int(num(schedule, "minute", 30)), second: 0, of: Date()) ?? time }
    }
    func save(replace: Bool = false) {
        let c = Calendar.current.dateComponents([.hour, .minute], from: time)
        model.run("harvest_schedule", ["enabled": enabled, "hour": c.hour ?? 21, "minute": c.minute ?? 30, "replace": replace]) { value in
            var settings = model.settings; settings["schedule"] = value; model.settings = settings
            model.notice = enabled ? L("Nightly harvest scheduled.") : L("Nightly harvest turned off.")
            model.loadVault()
        }
    }
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                PageIntro(icon: "tray.and.arrow.down", title: T("Session recap", "Oturum özeti"),
                          text: T("After you chat with your assistant in your notes folder, Carry picks out what is worth keeping (decisions, facts, unfinished work) into a draft; you go through it item by item on the Review page. The language of the drafts is on the General tab.",
                                  "Not klasöründe asistanınızla sohbet ettikten sonra Carry saklanmaya değer olanları (kararlar, bilgiler, yarım kalan işler) bir taslağa çıkarır; siz İncele sayfasında madde madde geçersiniz. Taslakların dili Genel sekmesinde."))
                GroupBox(L("Every evening")) {
                    VStack(alignment: .leading, spacing: 12) {
                        if foreign {
                            Text(L("The nightly harvest on this Mac belongs to another Carry workspace (%@). Saving here replaces it.", str(schedule, "workspace"))).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                        }
                        Toggle(L("Harvest finished chats every evening"), isOn: $enabled)
                        DatePicker(L("Time"), selection: $time, displayedComponents: .hourAndMinute).fixedSize().disabled(!enabled)
                        if let vault = schedule["vault"] as? String, !foreign { Text(L("Vault: ") + vault).font(.caption).foregroundStyle(.secondary).textSelection(.enabled) }
                        if schedule["installed"] as? Bool == true && schedule["loaded"] as? Bool == false && !foreign {
                            Text(T("macOS has not picked up the evening run. Save the evening plan again.", "macOS akşam çalışmasını yüklememiş. Akşam planını yeniden kaydedin.")).foregroundStyle(.orange).font(.callout)
                        }
                        Button(T("Save evening plan", "Akşam planını kaydet")) { if foreign { confirmReplace = true } else { save() } }.buttonStyle(.borderedProminent)
                        Text(T("Runs while you are logged in to this Mac.", "Bu Mac'te oturumunuz açıkken çalışır.")).font(.caption).foregroundStyle(.secondary)
                    }.padding(12).frame(maxWidth: .infinity, alignment: .leading)
                }
                .confirmationDialog(L("Replace the other workspace’s nightly harvest?"), isPresented: $confirmReplace) {
                    Button(T("Move the evening run to this setup", "Akşam çalışmasını bu kuruluma taşı"), role: .destructive) { save(replace: true) }
                } message: { Text(L("There is one nightly harvest per Mac user. The other workspace stops harvesting at night; its chat-end hooks keep working.")) }
                GroupBox(L("When a chat ends")) {
                    VStack(alignment: .leading, spacing: 8) {
                        if model.assistants["chat_end"] as? Bool == true {
                            Label(T("On for this notes folder", "Bu not klasörü için açık"), systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                            Text(L("Claude Code and Codex call Carry when a chat in the vault ends, and the next chat starts with a short state pack of open items and decisions. These hooks are set up by `carry setup` or on the Clients tab; Codex asks you to approve each hook once.")).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                            if model.assistants["checkpoint"] as? Bool == true {
                                Label(T("Also before a long chat is compacted", "Uzun bir sohbet sıkıştırılmadan önce de"), systemImage: "checkmark.circle").foregroundStyle(.green)
                                Text(T("Before Claude Code or Codex compacts a chat, Carry recaps it so far; the chat end then recaps only what came after.",
                                       "Claude Code ya da Codex bir sohbeti sıkıştırmadan önce Carry o ana kadarki kısmın özetini çıkarır; sohbet bitince yalnız sonrası özetlenir.")).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                            }
                        } else {
                            Label(T("Not set up for this notes folder", "Bu not klasörü için kurulu değil"), systemImage: "info.circle").foregroundStyle(.secondary)
                            Text(T("Notes folders created by Carry have this on from the start. For a folder you already had, run `carry session hooks --install` once on this Mac, or turn on the evening run above: it collects the day's chats in one go.",
                                   "Carry'nin oluşturduğu not klasörlerinde bu baştan açıktır. Önceden sahip olduğunuz bir klasör için bu Mac'te bir kez `carry session hooks --install` çalıştırın ya da yukarıdan akşam çalışmasını açın: günün sohbetlerini tek seferde toplar.")).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        }
                    }.padding(12).frame(maxWidth: .infinity, alignment: .leading)
                }
                GroupBox(L("Recent runs")) {
                    VStack(alignment: .leading, spacing: 10) {
                        let log = model.vault["harvest_log"] as? [String] ?? []
                        if log.isEmpty { Text(L("No runs logged yet.")).foregroundStyle(.secondary) }
                        else {
                            DisclosureGroup(T("Technical log", "Teknik kayıt")) {
                                Text(log.joined(separator: "\n")).font(.caption.monospaced()).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading).padding(.top, 6)
                            }
                        }
                        HStack {
                            if model.harvest["running"] as? Bool == true { ProgressView().controlSize(.small); Text(L("Harvest running…")) }
                            else { Button(L("Run harvest now")) { model.startHarvest() } }
                        }
                    }.padding(12).frame(maxWidth: .infinity, alignment: .leading)
                }
            }.padding(30).frame(maxWidth: .infinity, alignment: .leading)
        }.onAppear(perform: load).onChange(of: pretty(schedule)) { load() }
    }
}

struct GeneralSettings: View {
    @ObservedObject var model: Model
    var draftLanguage: Binding<String> {
        Binding(get: { str(model.settings, "draft_language", "English") },
                set: { value in model.run("harvest_language", ["language": value]) { model.settings = $0; model.loadVault(); model.notice = L("Draft language saved. It applies to every harvest: nightly, manual and at chat end.") } })
    }
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                PageIntro(icon: "gearshape", title: T("General", "Genel"), text: T("Language and help.", "Dil ve yardım."))
                GroupBox(L("Language")) {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack { Text(L("App language")); Spacer(); Picker(L("App language"), selection: $model.language) { Text("Türkçe").tag("tr"); Text("English").tag("en") }.pickerStyle(.segmented).labelsHidden().fixedSize() }
                        HStack { Text(T("Language of session recaps", "Oturum özetlerinin dili")); Spacer(); Picker(L("Language of drafts"), selection: draftLanguage) { Text("Türkçe").tag("Turkish"); Text("English").tag("English") }.pickerStyle(.segmented).labelsHidden().fixedSize() }
                        Text(T("Recaps of your chats and meetings are written in this language. Saved as soon as you pick.", "Sohbet ve toplantı özetleri bu dilde yazılır. Seçtiğiniz an kaydedilir.")).font(.caption).foregroundStyle(.secondary)
                    }.padding(12).frame(maxWidth: 520, alignment: .leading)
                }
                SuggestionSettings(model: model)
                GroupBox(T("Help", "Yardım")) {
                    VStack(alignment: .leading, spacing: 10) {
                        Text(T("New here, or setting up another Mac? The setup guide walks you through notes and assistants again. Nothing you already have is removed.",
                               "Yeni misiniz ya da başka bir Mac mi kuruyorsunuz? Kurulum rehberi sizi notlar ve asistanlar adımlarından yeniden geçirir. Mevcut hiçbir şey silinmez.")).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        Button(T("Open the setup guide", "Kurulum rehberini aç")) { model.startOnboarding() }
                    }.padding(12).frame(maxWidth: .infinity, alignment: .leading)
                }
                DisclosureGroup(T("Advanced", "Gelişmiş")) {
                    VStack(alignment: .leading, spacing: 16) {
                        GroupBox(T("Carry's settings folder", "Carry'nin ayar klasörü")) {
                            VStack(alignment: .leading, spacing: 10) {
                                Text(model.workspace).font(.callout.monospaced()).textSelection(.enabled)
                                Text(T("Holds Carry's settings and search data. Your notes are never stored here. Search data can always be rebuilt; do not delete this folder.",
                                       "Carry'nin ayarlarını ve arama verilerini tutar. Notlarınız asla burada saklanmaz. Arama verileri her zaman yeniden oluşturulabilir; bu klasörü silmeyin.")).font(.caption).foregroundStyle(.secondary)
                                FlowLayout {
                                    Button(L("Show in Finder")) { NSWorkspace.shared.open(URL(fileURLWithPath: model.workspace)) }
                                    Button(T("Open another settings folder", "Başka bir ayar klasörü aç")) { model.chooseWorkspace(create: false) }
                                }
                            }.padding(12).frame(maxWidth: .infinity, alignment: .leading)
                        }
                        DisclosureGroup(L("Diagnostics")) { Text(pretty(model.snapshot.filter { $0.key != "activity" })).font(.system(.caption, design: .monospaced)).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }
                    }.padding(.top, 8)
                }
            }.padding(30).frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

struct Sources: View {
    @ObservedObject var model: Model
    @State private var sourceID = "notes"
    @State private var writable = false
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                PageIntro(icon: "folder", title: T("Note folders", "Not klasörleri"),
                          text: T("Your knowledge base: the folders Carry reads notes from, your own and your team's. Removing one here never deletes any file.", "Bilgi bankanız: Carry'nin notları okuduğu klasörler, sizinkiler ve ekibinizinkiler. Buradan kaldırmak hiçbir dosyayı silmez."))
                ForEach(model.sources.indices, id: \.self) { i in
                    let source = model.sources[i]
                    SourceCard(model: model, source: source).id(str(source, "source_id") + pretty(source))
                }
                FlowLayout {
                Button(T("Add a notes folder…", "Not klasörü ekle…")) {
                    if let root = folder(T("Choose a folder that holds notes (.md files)", "Not (.md dosyaları) içeren bir klasör seçin")) {
                        let taken = Set(model.sources.map { str($0, "source_id") })
                        var sid = "notes", n = 2
                        while taken.contains(sid) { sid = "notes-\(n)"; n += 1 }
                        model.run("add_source", ["source_id": sid, "root": root, "writable": false]) { _ in model.notice = T("Folder added. Carry is reading it in the background.", "Klasör eklendi. Carry arka planda okuyor."); model.refresh() }
                    }
                }.buttonStyle(.borderedProminent)
                Button(T("Create a new notes folder…", "Yeni not klasörü oluştur…")) { model.onboardingStep = 1; model.onboarding = true }
                }
                DisclosureGroup(T("Advanced sources: GitHub, custom settings", "Gelişmiş kaynaklar: GitHub, özel ayarlar")) {
                    VStack(alignment: .leading, spacing: 16) {
                        GitHubSourceForm(model: model)
                        GroupBox(T("Add a folder with custom settings", "Özel ayarlarla klasör ekle")) {
                            VStack(alignment: .leading, spacing: 12) {
                                TextField(L("Source ID (letters, numbers, hyphen)"), text: $sourceID)
                                Toggle(L("Allow Carry to write records in this folder"), isOn: $writable)
                                Button(L("Choose folder and add")) {
                                    if let root = folder(L("Choose an existing Markdown folder or create a Carry records folder")) {
                                        model.run("add_source", ["source_id": sourceID, "root": root, "writable": writable]) { _ in model.notice = L("Source added. Indexing in the background."); model.refresh() }
                                    }
                                }
                            }.padding(12)
                        }
                    }.padding(.top, 8)
                }
            }.padding(30)
        }.disabled(model.snapshot.isEmpty)
    }
}

struct GitHubSourceForm: View {
    @ObservedObject var model: Model
    @State private var repository = ""
    @State private var githubID = "team"
    @State private var branch = ""
    @State private var contentFolder = ""
    var body: some View {
                GroupBox(L("Connect a GitHub knowledge base")) {
                    VStack(alignment: .leading, spacing: 12) {
                        Text(L("Choose a repository you can access. Carry keeps a read-only copy and checks for updates every five minutes while it is running."))
                        FlowLayout {
                            Button(L("Sign in to GitHub")) { model.run("github_login") { model.githubLogin = $0 } }
                            Button(L("Load my repositories")) { model.loadRepositories() }
                            Text(L(model.githubAccount)).foregroundStyle(.secondary)
                        }
                        if let code = model.githubLogin["user_code"] as? String {
                            HStack {
                                Text(L("Enter this code: ") + code).font(.title3.monospaced()).textSelection(.enabled)
                                Button(L("Copy code and open GitHub")) {
                                    NSPasteboard.general.clearContents(); NSPasteboard.general.setString(code, forType: .string)
                                    NSWorkspace.shared.open(URL(string: "https://github.com/login/device")!)
                                }
                                Button(L("Cancel sign-in")) { model.run("github_login_cancel") { model.githubLogin = $0 } }
                            }
                        }
                        if str(model.githubLogin, "state") == "failed" { Text(L("Sign-in did not finish. Try again.")).foregroundStyle(.red) }
                        if !model.repositories.isEmpty {
                            Picker(L("Repository"), selection: $repository) {
                                Text(L("Select a repository")).tag("")
                                ForEach(model.repositories.indices, id: \.self) { i in
                                    Text(str(model.repositories[i], "name")).tag(str(model.repositories[i], "name"))
                                }
                            }
                            if let page = model.nextRepositoryPage { Button(L("Load more repositories")) { model.loadRepositories(page: page) } }
                        }
                        TextField(L("Repository URL or owner/repository"), text: $repository)
                        HStack {
                            TextField(L("Source name"), text: $githubID)
                            TextField(L("Branch (default if blank)"), text: $branch)
                            TextField(L("Knowledge folder (whole repo if blank)"), text: $contentFolder)
                        }
                        Button(L("Connect and index")) {
                            model.run("github_connect", ["source_id": githubID, "repository": repository, "branch": branch, "folder": contentFolder]) {
                                model.job = $0; model.notice = $0["started"] as? Bool == false ? busyNotice : L("Connecting your repository in the background."); model.refresh()
                            }
                        }.buttonStyle(.borderedProminent).disabled(repository.isEmpty || githubID.isEmpty)
                        Text(L("GitHub remains the source of truth. Carry does not push changes to the repository.")).font(.caption).foregroundStyle(.secondary)
                    }.padding(12)
                }
    }
}

struct VaultForm: View {
    @ObservedObject var model: Model
    @State private var language = "Turkish"
    @State private var capture = false
    @State private var plan: [String: Any] = [:]
    var body: some View {
                GroupBox(L("Create a personal vault")) {
                    VStack(alignment: .leading, spacing: 12) {
                        Text(L("Start a personal knowledge vault in an empty folder: the operating guide for your assistant, templates, folders and a Git repository. Carry adds it as a source and connects Claude Code and Codex inside that folder. To use notes you already have, add their folder as a source instead."))
                        Picker(L("Language of your notes"), selection: $language) { Text(L("Türkçe")).tag("Turkish"); Text(L("English")).tag("English") }.pickerStyle(.segmented).onChange(of: language) { plan = [:] }
                        Toggle(L("Record my prompts in this vault (sources/carry) for later review"), isOn: $capture).onChange(of: capture) { plan = [:] }
                        Text(L("Only your own prompts are recorded, never replies or tool output. Masking is best effort. Leave this off if you only want search.")).font(.caption).foregroundStyle(.secondary)
                        Button(L("Choose an empty folder and preview")) {
                            if let target = folder(L("Choose or create an empty folder for your vault")) {
                                model.run("vault_preview", ["target": target, "language": language, "capture": capture]) { plan = $0 }
                            }
                        }.buttonStyle(.borderedProminent)
                        if !plan.isEmpty {
                            let files = plan["files"] as? [[String: Any]] ?? []
                            Text(str(plan, "target")).font(.callout).textSelection(.enabled)
                            Text(L("%d files will be created. Nothing is written until you confirm.", files.count))
                            ScrollView { LazyVStack(alignment: .leading) { ForEach(files.indices, id: \.self) { i in Text(str(files[i], "status") + "  " + str(files[i], "rel")).font(.caption.monospaced()) } } }.frame(maxHeight: 140)
                            FlowLayout {
                                Button(L("Create vault")) {
                                    model.run("vault_apply", ["id": str(plan, "id")]) { value in
                                        plan = [:]
                                        model.notice = L("Vault created at %@. Open this folder in Claude Code or Codex, approve the Carry server, then open it in Obsidian if you use it. Indexing runs in the background.", str(value, "target"))
                                        model.refresh()
                                    }
                                }.buttonStyle(.borderedProminent)
                                Button(L("Cancel")) { plan = [:] }
                            }
                        }
                    }.padding(12)
                }
    }
}

struct SourceCard: View {
    @ObservedObject var model: Model
    let source: [String: Any]
    @State private var exclusions = ""
    @State private var writable = false
    @State private var files: [String] = []
    @State private var confirmRemove = false
    @State private var listed = false
    var sid: String { str(source, "source_id") }
    var isGitHub: Bool { (source["github"] as? [String: Any])?.isEmpty == false }
    var patterns: [String] { exclusions.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty } }
    var dirty: Bool { writable != (source["writable"] as? Bool == true) || patterns != (source["exclude"] as? [String] ?? []) }
    var body: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 10) {
                FlowLayout {
                    Image(systemName: isGitHub ? "network" : "folder.fill").foregroundStyle(Color.accentColor)
                    Text(isGitHub ? sid : URL(fileURLWithPath: str(source, "root")).lastPathComponent).font(.headline)
                    Badge(text: isGitHub ? "GitHub" : (source["writable"] as? Bool == true ? T("Carry may add records", "Carry kayıt ekleyebilir") : T("your notes are not changed", "notlarınız değiştirilmez")))
                    if source["root_available"] as? Bool == false { Badge(text: T("folder not found", "klasör bulunamadı"), color: .red) }
                    if !isGitHub || source["root_available"] as? Bool != false { Button(T("Show notes", "Notları göster")) { model.switchVault(sid); model.page = "Vault" } }
                    Button(T("Remove from Carry…", "Carry'den çıkar…"), role: .destructive) { confirmRemove = true }
                }
                if source["root_available"] as? Bool == false && !isGitHub {
                    HStack {
                        Text(T("Carry cannot find this folder. It may have been moved, renamed or be on a disconnected drive.", "Carry bu klasörü bulamıyor. Taşınmış, adı değişmiş ya da bağlı olmayan bir diskte olabilir.")).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
                        Button(T("Choose its new location…", "Klasörün yeni yerini seç…")) {
                            if let root = folder(T("Where is this folder now?", "Bu klasör şimdi nerede?")) {
                                model.run("source_remove", ["source_id": sid]) { _ in
                                    model.run("add_source", ["source_id": sid, "root": root, "writable": source["writable"] as? Bool == true]) { _ in model.refresh() }
                                }
                            }
                        }
                    }
                }
                if let github = source["github"] as? [String: Any], let repo = github["repository"] as? String {
                    Text(repo + " · " + str(github, "branch"))
                    HStack {
                        Text(L("Commit ") + String(str(github, "commit").prefix(8))).font(.caption.monospaced())
                        if let synced = github["synced_at"] as? Double { Text(Date(timeIntervalSince1970: synced), style: .relative).font(.caption); Text(L("ago")).font(.caption) }
                        Button(L("Sync now")) { model.run("github_sync", ["source_id": sid]) { model.job = $0 } }
                    }
                } else { Text(str(source,"root")).textSelection(.enabled).font(.callout).foregroundStyle(.secondary) }
                DisclosureGroup(T("Settings for this folder", "Bu klasörün ayarları")) {
                    VStack(alignment: .leading, spacing: 10) {
                        Toggle(T("Carry may add its own records here (in a carry/ sub-folder)", "Carry buraya kendi kayıtlarını ekleyebilir (carry/ alt klasörüne)"), isOn: $writable).disabled(isGitHub)
                        HStack(spacing: 4) {
                            Text(T("Leave out of search", "Aramaya dahil etme")).fontWeight(.medium)
                            InfoButton(text: T("Folders or files listed here stay visible on the Notes page but your assistant never gets them. Separate with commas. Example: +, x, drafts/old",
                                               "Burada yazan klasör ya da dosyalar Notlar sayfasında görünür ama asistanınıza asla verilmez. Virgülle ayırın. Örnek: +, x, taslaklar/eski"))
                        }
                        TextField(L("Excluded paths or patterns, separated by commas"), text: $exclusions, axis: .vertical).lineLimit(1...4)
                        FlowLayout {
                            Button(L("Save")) {
                                model.run("settings_update", ["sources": [sid: ["writable": writable, "exclude": patterns]]]) { value in
                                    model.settings = value; model.notice = L("Source saved. Re-indexing in the background."); model.refresh()
                                }
                            }.buttonStyle(.borderedProminent).disabled(!dirty)
                            Button(T("List searchable files", "Aranabilir dosyaları listele")) { model.run("source_files", ["source_id": sid]) { files = $0["files"] as? [String] ?? []; listed = true } }
                        }
                        if listed && files.isEmpty { Text(T("No file in this folder is included in search. Check what is left out above.", "Bu klasörde aramaya dahil dosya yok. Yukarıda neyin dışarıda bırakıldığını kontrol edin.")).foregroundStyle(.secondary) }
                        if !files.isEmpty {
                            Text(L("%d files indexed", files.count))
                            ScrollView { LazyVStack(alignment: .leading) { ForEach(files, id: \.self) { Text($0).font(.caption).textSelection(.enabled) } } }.frame(maxHeight: 160)
                        }
                    }.padding(.top, 8)
                }
            }.padding(10)
            .onAppear {
                exclusions = (source["exclude"] as? [String] ?? []).joined(separator: ", ")
                writable = source["writable"] as? Bool == true
            }
            .confirmationDialog(T("Remove “\(URL(fileURLWithPath: str(source, "root")).lastPathComponent)” from Carry?", "“\(URL(fileURLWithPath: str(source, "root")).lastPathComponent)” Carry'den çıkarılsın mı?"), isPresented: $confirmRemove) {
                Button(L("Remove source"), role: .destructive) { model.run("source_remove", ["source_id": sid]) { value in model.settings = value; model.closeNote(); model.vaultSource = ""; model.notice = L("Source removed. Its files were not touched."); model.refresh() } }
            } message: { Text(L("Carry stops searching this source. Its folder and files stay exactly as they are.")) }
        }
    }
}

struct Search: View {
    @ObservedObject var model: Model
    var initialQuery: String? = nil
    @State private var query = ""
    @State private var asked = ""
    @State private var result: [String: Any] = [:]
    var diagnostics: [String: Any] { result["diagnostics"] as? [String: Any] ?? [:] }
    var frame: [String: Any]? { diagnostics["timeframe"] as? [String: Any] }
    var hits: [[String: Any]] { result["evidence"] as? [[String: Any]] ?? [] }
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                PageIntro(icon: "text.magnifyingglass", title: T("Search notes", "Notlarda ara"),
                          text: T("Type a question and Carry shows the parts of your notes it would give your assistant. No chat answer is written here.",
                                  "Bir soru yazın; Carry asistanınıza vereceği not bölümlerini göstersin. Burada sohbet yanıtı oluşturulmaz."))
                HStack {
                    TextField(L("Ask a question in Turkish or English"), text: $query).textFieldStyle(.roundedBorder).onSubmit(search)
                    Button(Lang.code == "tr" ? "Ara" : "Search", action: search).buttonStyle(.borderedProminent).disabled(query.trimmingCharacters(in: .whitespaces).isEmpty)
                }
                Label(T("Tip: time words such as “last week”, “yesterday”, “last 7 days” or “in September” limit the search to notes from those dates.",
                        "İpucu: “geçen hafta”, “dün”, “son 7 gün”, “Eylül'de” gibi zaman ifadeleri aramayı o tarihlerdeki notlarla sınırlar."), systemImage: "calendar")
                    .font(.callout).foregroundStyle(.secondary)
                if model.ownNotes == 0 {
                    FlowLayout {
                        Text(T("Add a note first; then there is something to search.", "Önce bir not ekleyin; sonra aranacak bir şey olur.")).foregroundStyle(.secondary)
                        Button(T("Write my first note", "İlk notumu yaz")) { model.showNewNote = true }
                    }
                } else if result.isEmpty {
                    FlowLayout(spacing: 8) {
                        Text(T("Try:", "Deneyin:")).foregroundStyle(.secondary)
                        ForEach([T("What did we do last week?", "Geçen hafta ne yaptık?"), T("What happened in the last 7 days?", "Son 7 günde neler oldu?"), T("Which tasks are not finished?", "Hangi işler tamamlanmadı?"), T("What are my preferences?", "Tercihlerim neler?")], id: \.self) { q in
                            Button(q) { query = q; search() }.buttonStyle(.bordered).controlSize(.small)
                        }
                    }
                }
                if !result.isEmpty { summary }
                if frame?["listing"] as? Bool == true { groupedByDay } else {
                    ForEach(hits.indices, id: \.self) { i in card(hits[i]) }
                }
                if !hits.isEmpty { Text(L("These are source passages. Check that they answer your question before relying on them.")).font(.caption).foregroundStyle(.secondary) }
            }.padding(30)
        }.disabled(model.snapshot.isEmpty)
        .onAppear { if let q = initialQuery, result.isEmpty { query = q; search() } }
    }

    /// One plain sentence on what Carry did with the question, and why there are this many results.
    @ViewBuilder var summary: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 10) {
                if let f = frame {
                    HStack(spacing: 8) {
                        Image(systemName: "calendar").foregroundStyle(Color.accentColor)
                        Text(T("“\(str(f, "phrase"))” = \(rangeLabel(f))", "“\(str(f, "phrase"))” = \(rangeLabel(f))")).fontWeight(.semibold)
                    }
                    let docs = Int(num(f, "documents"))
                    if docs == 0 {
                        Text(T("No note is dated in this period. Carry reads dates from file names, dated headings and created/date fields.",
                               "Bu tarihlerde tarihlenmiş bir not yok. Carry tarihleri dosya adlarından, tarihli başlıklardan ve oluşturulma/tarih alanlarından okur.")).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    } else if f["listing"] as? Bool == true && f["topic_filtered"] as? Bool == true {
                        Text(T("\(docs) notes from this period mention “\(str(f, "topic", str(f, "residual")))”; newest first. None of them answered the question directly, so check them yourself.",
                               "Bu tarihlerde “\(str(f, "topic", str(f, "residual")))” geçen \(docs) not var; en yeniden eskiye. Hiçbiri soruyu doğrudan yanıtlamadığı için kendiniz göz atın.")).fixedSize(horizontal: false, vertical: true)
                    } else if f["listing"] as? Bool == true {
                        Text(hits.count < docs
                             ? T("\(docs) notes are dated in this period; the newest \(hits.count) are shown, one passage from each.", "Bu tarihlerde \(docs) not var; en yeni \(hits.count) tanesi, her birinden bir bölümle gösteriliyor.")
                             : T("\(docs) notes are dated in this period; all are shown, newest first.", "Bu tarihlerde \(docs) not var; hepsi en yeniden eskiye gösteriliyor.")).fixedSize(horizontal: false, vertical: true)
                        if hits.count < docs { Text(T("To see the rest, ask about a shorter period (for example “yesterday”) or add a topic.", "Kalanları görmek için daha kısa bir dönem sorun (örneğin “dün”) ya da bir konu ekleyin.")).font(.caption).foregroundStyle(.secondary) }
                    } else {
                        let inside = Int(num(f, "inside"))
                        Text(inside > 0
                             ? T("First \(inside) result(s) from this period, then related notes from other dates (the question may be about something that happened then but was written down later).",
                                 "Önce bu dönemden \(inside) sonuç, ardından diğer tarihlerden ilgili notlar (soru o dönemde olan ama sonradan yazılan bir şey hakkında olabilir).")
                             : T("Nothing from this period answers the question directly; related notes from other dates are shown.",
                                 "Bu dönemden soruyu doğrudan yanıtlayan bir şey yok; diğer tarihlerden ilgili notlar gösteriliyor.")).fixedSize(horizontal: false, vertical: true)
                    }
                    FlowLayout(spacing: 6) {
                        Text(T("Other periods:", "Başka dönem:")).font(.caption).foregroundStyle(.secondary)
                        ForEach(periods, id: \.0) { p in
                            Button(p.0) { query = asked.replacingOccurrences(of: str(f, "phrase"), with: p.1); search() }.buttonStyle(.bordered).controlSize(.small)
                        }
                    }
                } else if str(result, "status") == "evidence" {
                    let rejected = Int(num(diagnostics, "rejected_candidates"))
                    Text(rejected > 0
                         ? T("Carry looked at \(hits.count + rejected) passages and kept the \(hits.count) that best fit the question; \(rejected) did not fit well enough.",
                             "Carry \(hits.count + rejected) not bölümüne baktı; soruya en iyi uyan \(hits.count) tanesini tuttu, \(rejected) tanesi yeterince uymadığı için elendi.")
                         : T("\(hits.count) passage(s) from your notes, best match first.", "Notlarınızdan \(hits.count) bölüm, en uygun olan önce.")).fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: 4) {
                        Text(T("Why only a few?", "Neden az sonuç?")).font(.caption).foregroundStyle(.secondary)
                        InfoButton(text: T("Carry gives your assistant only passages that fit the question, so it is not misled by loosely related text. Name the topic, person or project, or add a time (“last week”), to get more.",
                                           "Carry asistanınıza yalnızca soruya uyan bölümleri verir; böylece asistan gevşek bağlantılı metinlerle yanılmaz. Daha fazla sonuç için konuyu, kişiyi ya da projeyi adıyla yazın veya bir zaman ekleyin (“geçen hafta”)."))
                    }
                }
                if str(result, "status") == "no_evidence" && frame == nil {
                    Text(T("No part of your notes answers this question closely enough.", "Notlarınızda bu soruyu yeterince yakından yanıtlayan bir bölüm bulunamadı.")).fontWeight(.medium)
                    Text(T("Try the name of the project or person, other words, or a time such as “last week”.", "Proje ya da kişinin adını, başka kelimeleri ya da “geçen hafta” gibi bir zamanı deneyin.")).foregroundStyle(.secondary)
                }
                if str(result, "status") == "unavailable" { Text(L("The index is not ready yet. Check the background task status.")) }
            }.padding(10).frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    var periods: [(String, String)] {
        Lang.code == "tr"
            ? [("Dün", "dün"), ("Bu hafta", "bu hafta"), ("Geçen hafta", "geçen hafta"), ("Son 7 gün", "son 7 gün"), ("Son 30 gün", "son 30 gün")]
            : [("Yesterday", "yesterday"), ("This week", "this week"), ("Last week", "last week"), ("Last 7 days", "last 7 days"), ("Last 30 days", "last 30 days")]
    }

    var groupedByDay: some View {
        let days = Array(Set(hits.map { str($0, "date", "") })).sorted(by: >)
        return ForEach(days, id: \.self) { day in
            VStack(alignment: .leading, spacing: 8) {
                Text(dayLabel(day)).font(.headline).padding(.top, 6)
                ForEach(hits.indices.filter { str(hits[$0], "date", "") == day }, id: \.self) { i in card(hits[i], showDate: false) }
            }
        }
    }

    func card(_ hit: [String: Any], showDate: Bool = true) -> some View {
        SearchHitCard(model: model, hit: hit, showDate: showDate)
    }

    func rangeLabel(_ f: [String: Any]) -> String {
        let s = dayLabel(str(f, "start"), weekday: false), e = dayLabel(str(f, "end"), weekday: false)
        return s == e ? s : s + " – " + e
    }

    func search() {
        guard !query.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        asked = query
        model.run("recall", ["query": query]) { result = $0 }
    }
}

/// "18 Eylül 2026 Cuma" from an ISO date, in the app language.
func dayLabel(_ iso: String, weekday: Bool = true) -> String {
    let parse = DateFormatter(); parse.dateFormat = "yyyy-MM-dd"; parse.locale = Locale(identifier: "en_US_POSIX")
    guard let date = parse.date(from: iso) else { return iso.isEmpty ? T("Undated", "Tarihsiz") : iso }
    let out = DateFormatter(); out.locale = Lang.locale; out.setLocalizedDateFormatFromTemplate(weekday ? "d MMMM yyyy EEEE" : "d MMMM yyyy")
    return out.string(from: date)
}

struct SearchHitCard: View {
    @ObservedObject var model: Model
    let hit: [String: Any]
    let showDate: Bool
    @State private var expanded = false
    /// Indexed passages start with "Title - " or "Title > Heading" for search; the card already shows both.
    var passage: String {
        var text = str(hit, "text")
        let title = str(hit, "title"), heading = str(hit, "heading", "")
        for prefix in [title + " > " + heading, title + " - ", title] where !title.isEmpty && text.hasPrefix(prefix) {
            text = String(text.dropFirst(prefix.count)); break
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    var body: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Text(str(hit, "title")).font(.headline).lineLimit(2)
                    Spacer()
                    if showDate, let day = hit["date"] as? String { Badge(text: dayLabel(day, weekday: false)) }
                    if hit["in_range"] as? Bool == false { Badge(text: T("other date", "başka tarih"), color: .orange) }
                    if let score = hit["relevance_score"] as? NSNumber {
                        let v = score.doubleValue
                        Badge(text: v >= 0.8 ? T("strong match", "güçlü eşleşme") : v >= 0.5 ? T("good match", "iyi eşleşme") : T("weak match", "zayıf eşleşme"),
                              color: v >= 0.8 ? .green : v >= 0.5 ? .accentColor : .secondary)
                    }
                }
                HStack(spacing: 6) {
                    let sid = str(hit, "source_id")
                    if !sid.isEmpty {
                        Label(model.sourceLabel(id: sid), systemImage: model.isReadOnly(sid) ? "cloud" : "books.vertical").lineLimit(1)
                            .help(T("The notes folder this passage comes from", "Bu bölümün geldiği not klasörü"))
                        Text("›")
                    }
                    Text(folderLabel(str(hit, "path").contains("/") ? String(str(hit, "path").split(separator: "/").dropLast().joined(separator: "/")) : "(root)"))
                    if let heading = hit["heading"] as? String, !heading.isEmpty, heading != "summary", heading != str(hit, "title") { Text("› " + heading).lineLimit(1) }
                }.font(.caption).foregroundStyle(.secondary)
                Text(passage).textSelection(.enabled).lineLimit(expanded ? nil : 6).fixedSize(horizontal: false, vertical: true)
                HStack {
                    if str(hit, "text").count > 420 { Button(expanded ? T("Show less", "Daha az göster") : T("Show more", "Devamını göster")) { expanded.toggle() }.buttonStyle(.link) }
                    Spacer()
                    if let url = hit["url"] as? String, let link = URL(string: url) { Link(L("Open this version on GitHub"), destination: link) }
                    if model.browsableSources.contains(where: { str($0, "source_id") == str(hit, "source_id") }) {
                        Button(T("Open note", "Notu aç")) { model.openNote(str(hit, "path"), source: str(hit, "source_id")) }
                    }
                }
            }.padding(8).frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

struct Connections: View {
    @ObservedObject var model: Model
    @State private var client = "claude"
    @State private var source = ""
    @State private var project = ""
    @State private var executable = ""
    @State private var prompts = false
    @State private var proposals = false
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                PageIntro(icon: "person.2.wave.2", title: T("Assistants", "Asistanlar"),
                          text: T("The AI tools Carry connects to your knowledge base. Connect the ones you use; opened in your notes folder, they search your notes through Carry and show which notes they used.",
                                  "Carry'nin bilgi bankanıza bağladığı yapay zekâ araçları. Kullandıklarınızı bağlayın; not klasörünüzde açtığınızda Carry üzerinden notlarınızda arar ve hangi notları kullandıklarını gösterirler."))
                AssistantCard(model: model, client: "claude")
                AssistantCard(model: model, client: "codex")
                PromptCapture(model: model)
                DisclosureGroup(isExpanded: $model.connectionFormOpen) {
                VStack(alignment: .leading, spacing: 18) {
                GroupBox(L("Project connection")) {
                    VStack(alignment: .leading, spacing: 12) {
                        Picker(L("Client"), selection: $client) { Text(L("Claude Code")).tag("claude"); Text(L("Codex")).tag("codex") }.pickerStyle(.segmented)
                        HStack { Text(project.isEmpty ? L("No project selected") : project).lineLimit(2).textSelection(.enabled); Spacer(); Button(L("Choose project")) { if let p = folder(L("Select the client’s project folder")) { project = p; model.preview = [:] } } }
                        TextField(L("Client executable (optional; auto-detect by default)"), text: $executable)
                        Picker(L("Write destination"), selection: $source) {
                            Text(L("Choose a writable source")).tag("")
                            ForEach(model.sources.filter { $0["writable"] as? Bool == true }.indices, id: \.self) { i in
                                let sources = model.sources.filter { $0["writable"] as? Bool == true }
                                Text(str(sources[i],"source_id")).tag(str(sources[i],"source_id"))
                            }
                        }
                        Toggle(L("Capture whole user prompts in this project"), isOn: $prompts)
                        Text(L("Only user prompts are captured. Replies and tool output are excluded. Masking is best effort. Each event becomes an unaccepted draft.")).font(.caption).foregroundStyle(.secondary)
                        Toggle(L("Allow this client to propose draft decisions"), isOn: $proposals)
                        Text(L("Unchecked options leave existing opt-ins unchanged. Pausing configured capture also pauses this client’s proposals.")).font(.caption).foregroundStyle(.secondary)
                        Text(L("These files are project-local (.mcp.json / .claude or .codex). Their paths may appear in version control; inspect them before sharing your project.")).font(.caption).foregroundStyle(.secondary)
                        Button(L("Preview connection changes")) {
                            model.run("connection_preview", ["client": client, "project": project, "source_id": source, "prompts": prompts, "proposals": proposals, "executable": executable]) { model.preview = $0 }
                        }.buttonStyle(.borderedProminent).disabled(project.isEmpty || ((prompts || proposals) && source.isEmpty))
                    }.padding(12)
                }
                if !model.preview.isEmpty {
                    GroupBox(L("Exact changes · ") + str(model.preview,"client")) {
                        VStack(alignment: .leading, spacing: 12) {
                            Text(str(model.preview,"summary", L("No changes"))).font(.system(.caption, design: .monospaced)).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                            Text(str(model.preview,"trust")).font(.callout)
                            Button(L("Apply these changes")) { model.run("connection_apply", ["id": str(model.preview,"id")]) { model.notice = str($0,"trust"); model.preview = [:]; model.refresh() } }.buttonStyle(.borderedProminent)
                        }.padding(12)
                    }
                }
                ForEach(model.connections.indices, id: \.self) { i in
                    let connection = model.connections[i]
                    HStack {
                        VStack(alignment: .leading) { Text(str(connection,"client") + " · " + str(connection,"state")); Text(str(connection,"project")).font(.caption).textSelection(.enabled) }
                        Spacer()
                        if str(connection,"state") != "rolled_back" {
                            Button(L("Roll back setup")) { model.run("connection_rollback", ["id": str(connection,"id")]) { _ in model.notice = L("Setup rolled back. Restart the client. Existing records are retained."); model.refresh() } }
                        }
                    }
                }
                }.padding(.top, 8)
                } label: { Text(T("Advanced: connect another project folder, record prompts, undo a connection", "Gelişmiş: başka bir proje klasörünü bağla, istemleri kaydet, bağlantıyı geri al")) }
            }.padding(30)
        }.disabled(model.snapshot.isEmpty)
    }
}

struct Activity: View {
    @ObservedObject var model: Model
    @State private var pendingOnly = false
    var entries: [[String: Any]] { model.activity.filter { !pendingOnly || str($0,"state") == "draft" } }
    var body: some View {
        HSplitView {
            VStack(alignment: .leading, spacing: 14) {
                Button { model.page = "Review" } label: { Label(pageName("Review"), systemImage: "chevron.left") }.buttonStyle(.link)
                Text(pageName("Proposals")).font(.title.bold())
                Text(T("Changes your assistant proposes to your existing notes. Accept or reject each one here. (New session recaps are on the Review page.)",
                       "Asistanınızın mevcut notlarınız için önerdiği değişiklikler. Her birini burada kabul edin ya da reddedin. (Yeni oturum özetleri İncele sayfasındadır.)")).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Toggle(T("Only those waiting for approval", "Yalnız onay bekleyenler"), isOn: $pendingOnly)
                ForEach(model.adapters.indices, id: \.self) { i in
                    let adapter = model.adapters[i]
                    VStack(alignment: .leading, spacing: 4) {
                        Text(str(adapter,"client").capitalized + " · " + str(adapter,"state")).font(.caption.weight(.medium))
                        if let receipt = adapter["receipt"] as? [String: Any] {
                            Text(str(receipt,"at")).font(.caption2).foregroundStyle(.secondary)
                            if let sid = receipt["source_id"] as? String, let path = receipt["event_path"] as? String { Button(L("Inspect captured event")) { model.openSource(sid, path) }.font(.caption) }
                        }
                        if let action = adapter["action"] as? String { Text(action).font(.caption2).foregroundStyle(.secondary) }
                    }
                }
                if entries.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(model.activity.isEmpty ? T("No proposals have arrived yet.", "Henüz hiç öneri gelmedi.") : T("Nothing waits for your approval.", "Onayınızı bekleyen öneri yok.")).fontWeight(.medium)
                        Text(T("This page fills only when an assistant asks to correct one of your notes: instead of editing the note itself, it sends a proposal here for your yes or no. That happens rarely, so an empty page is normal.",
                               "Bu sayfa yalnızca bir asistan notlarınızdan birini düzeltmek istediğinde dolar: notu kendisi değiştirmek yerine öneriyi evet ya da hayır demeniz için buraya gönderir. Bu seyrek olur; sayfanın boş olması normaldir.")).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        Text(T("New session recaps are reviewed on the Review page.", "Yeni oturum özetlerini İncele sayfasında inceleyebilirsiniz.")).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        Button(T("Open Review", "İncele'yi aç")) { model.page = "Review" }.buttonStyle(.link)
                        Button(T("Open drafts", "Taslakları aç")) { model.showVault("drafts") }.buttonStyle(.link)
                        if !model.anyAssistantConnected { Button(L("Connect a client")) { model.page = "Settings"; model.settingsTab = "Clients" }.buttonStyle(.link) }
                    }.padding(.top, 16)
                }
                List(entries.indices, id: \.self) { i in
                    let item = entries[i]
                    Button { model.inspect(item) } label: {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(str(item,"title", str(item,"path"))).lineLimit(2)
                            Text(str(item,"state").capitalized + " · rev " + str(item,"revision")).font(.caption).foregroundStyle(.secondary)
                        }.padding(.vertical, 6).frame(maxWidth: .infinity, alignment: .leading)
                    }.buttonStyle(.plain).accessibilityLabel(L("Review") + " " + str(item,"state") + " " + str(item,"record_id"))
                }.listStyle(.inset)
            }.padding(24).frame(minWidth: 240, idealWidth: 300, maxWidth: 360)
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if model.review.isEmpty && entries.isEmpty {
                        Heading(title: T("Nothing to review", "İncelenecek bir şey yok"), subtitle: T("When your assistant proposes a change to one of your notes, it appears on the left.", "Asistanınız notlarınızdan biri için değişiklik önerdiğinde solda görünür."))
                    } else if model.review.isEmpty {
                        Heading(title: T("Pick a proposal", "Bir öneri seçin"), subtitle: T("On the left, pick a proposal to see what it would change and where it came from. Accepting applies exactly the version you read.", "Soldan bir öneri seçin; neyi değiştireceğini ve nereden geldiğini görün. Kabul ettiğinizde tam olarak okuduğunuz sürüm uygulanır."))
                    } else {
                        Heading(title: str(model.review,"state").capitalized + " decision", subtitle: str(model.review,"source_id") + " · revision " + str(model.review,"revision"))
                        Text(str(model.review,"record_id")).font(.caption.monospaced()).textSelection(.enabled)
                        if let conflict = model.review["conflict"] as? String { Text(L("Conflict: ") + conflict).foregroundStyle(.red) }
                        if let target = model.review["target"] as? [String: Any] { Text(L("Corrects ") + str(target,"source_id") + ":" + str(target,"path") + " · rev " + str(target,"revision")).font(.callout).textSelection(.enabled) }
                        Text(str(model.review,"content")).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                        GroupBox(L("Change from current decision")) { Text(str(model.review,"diff")).font(.system(.callout, design: .monospaced)).textSelection(.enabled).padding(10).frame(maxWidth: .infinity, alignment: .leading) }
                        Button(L("Open decision Markdown")) { model.openSource(str(model.review,"source_id"), str(model.review,"path")) }
                        let refs = model.review["sources"] as? [String] ?? []
                        ForEach(refs, id: \.self) { ref in
                            Button(L("Open source: ") + ref) {
                                let parts = ref.split(separator: ":", maxSplits: 1).map(String.init)
                                if parts.count == 2 { model.openSource(parts[0], parts[1]) }
                            }
                        }
                        if str(model.review,"state") == "draft" {
                            Text(L("History stays on disk. If the draft or its target changes, acceptance is refused; reload the decision before reviewing again.")).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }.padding(28).frame(maxWidth: .infinity, alignment: .leading)
            }.safeAreaInset(edge: .bottom) {
                if str(model.review,"state") == "draft" {
                    FlowLayout {
                        Button(L("Accept this revision")) { model.finish("accept") }.buttonStyle(.borderedProminent).disabled(model.review["conflict"] is String)
                        Button(L("Reject draft")) { model.finish("reject") }
                        Text(L("Revision ") + str(model.review,"revision")).font(.caption).foregroundStyle(.secondary)
                    }.padding(16).background(Color(nsColor: .windowBackgroundColor))
                }
            }.frame(minWidth: 390)
        }
    }
}

// MARK: - Map

/// Categorical slots for topics, stepped separately for light and dark. Hues are assigned
/// in this fixed order (largest topic first); topics past the eighth stay neutral.
let topicPalette: [(UInt32, UInt32)] = [(0x2a78d6, 0x3987e5), (0xeb6834, 0xd95926), (0x1baf7a, 0x199e70), (0xeda100, 0xc98500),
                                        (0xe87ba4, 0xd55181), (0x008300, 0x008300), (0x4a3aa7, 0x9085e9), (0xe34948, 0xe66767)]
func topicColor(_ slot: Int?) -> Color {
    guard let slot, slot >= 0, slot < topicPalette.count else { return Color.secondary }
    let (light, dark) = topicPalette[slot]
    return Color(nsColor: NSColor(name: nil) { appearance in
        let hex = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
        return NSColor(srgbRed: CGFloat((hex >> 16) & 0xff) / 255, green: CGFloat((hex >> 8) & 0xff) / 255, blue: CGFloat(hex & 0xff) / 255, alpha: 1)
    })
}

/// The map's data parsed once per load, so drawing never touches dictionaries. The links are
/// turned into paths here, in the map's own coordinates: a frame only scales and moves them.
struct MapData: Equatable {
    struct Node { let path: String; let title: String; let folder: String; let type: String; let point: CGPoint; let cluster: Int; let radius: CGFloat; let degree: Double }
    struct Topic: Equatable { let id: Int; let label: String; let size: Int; let centre: CGPoint; let r: CGFloat; let slot: Int?; let unlinked: Bool }
    var id = UUID()
    var nodes: [Node] = []
    var topics: [Topic] = []
    var edges: [(Int, Int)] = []
    var neighbours: [[Int]] = []
    var bounds = CGRect(x: -1, y: -1, width: 2, height: 2)
    var sourceId = ""
    var folders: [String] = []
    var available: [String] = []
    var truncated = false
    var semantic = true
    var colors: [Int: Color] = [:]
    /// Links inside each topic, links between topics, and the latter again per topic for a focused one.
    var inner: [(cluster: Int, path: Path)] = []
    var across = Path()
    var acrossOf: [Int: Path] = [:]
    /// Most-linked first: the order in which notes get their titles drawn.
    var byDegree: [Int] = []
    /// The most-linked notes, drawn with a soft halo.
    var hubs: Set<Int> = []
    var indexOf: [String: Int] = [:]
    var search: [String] = []
    init() {}
    init(_ v: [String: Any]) {
        sourceId = str(v, "source_id", ""); folders = v["folders"] as? [String] ?? []; available = v["available_folders"] as? [String] ?? []
        truncated = v["truncated"] as? Bool == true
        semantic = v["semantic"] as? Bool != false
        topics = (v["clusters"] as? [[String: Any]] ?? []).map { c in
            Topic(id: Int(num(c, "id")), label: str(c, "label", ""), size: Int(num(c, "size")), centre: CGPoint(x: num(c, "x"), y: num(c, "y")),
                  r: num(c, "r"), slot: (c["color"] as? NSNumber)?.intValue, unlinked: c["unlinked"] as? Bool == true)
        }
        colors = Dictionary(uniqueKeysWithValues: topics.map { ($0.id, topicColor($0.slot)) })
        var full: [String] = []
        nodes = (v["nodes"] as? [[String: Any]] ?? []).map { n in
            let path = str(n, "path", ""), title = str(n, "title", "")
            full.append(title.lowercased())
            return Node(path: path, title: title.count > 40 ? String(title.prefix(38)) + "…" : title,
                        folder: path.contains("/") ? String(path[..<path.lastIndex(of: "/")!]) : "", type: str(n, "type", ""),
                        point: CGPoint(x: num(n, "x"), y: num(n, "y")), cluster: Int(num(n, "cluster")),
                        radius: 3 + min(7, sqrt(num(n, "degree")) * 1.1), degree: num(n, "degree"))
        }
        search = full
        indexOf = Dictionary(nodes.indices.map { (nodes[$0].path, $0) }, uniquingKeysWith: { first, _ in first })
        neighbours = Array(repeating: [], count: nodes.count)
        var innerPaths: [Int: Path] = [:]
        for e in v["edges"] as? [[Int]] ?? [] where e.count == 2 && e[0] < nodes.count && e[1] < nodes.count {
            let (a, b) = (e[0], e[1])
            edges.append((a, b)); neighbours[a].append(b); neighbours[b].append(a)
            let ca = nodes[a].cluster, cb = nodes[b].cluster
            if ca == cb {
                MapData.curve(&innerPaths[ca, default: Path()], nodes[a].point, nodes[b].point)
            } else {
                MapData.curve(&across, nodes[a].point, nodes[b].point)
                MapData.curve(&acrossOf[ca, default: Path()], nodes[a].point, nodes[b].point)
                MapData.curve(&acrossOf[cb, default: Path()], nodes[a].point, nodes[b].point)
            }
        }
        inner = innerPaths.sorted { $0.key < $1.key }.map { (cluster: $0.key, path: $0.value) }
        byDegree = nodes.indices.sorted { nodes[$0].degree > nodes[$1].degree }
        if let floor = byDegree.dropFirst(max(0, nodes.count / 12)).first.map({ max(3, nodes[$0].degree) }) {
            hubs = Set(byDegree.prefix { nodes[$0].degree >= floor && nodes[$0].degree >= 3 })
        }
        if !topics.isEmpty {
            var r = CGRect.null
            for t in topics { let rad = t.r * 1.2; r = r.union(CGRect(x: t.centre.x - rad, y: t.centre.y - rad * 1.4, width: rad * 2, height: rad * 2.4)) }
            bounds = r
        }
    }
    static func == (a: MapData, b: MapData) -> Bool { a.id == b.id }
    /// A gentle bend, always to the same side: the links read as a web rather than a mesh of strokes.
    static func curve(_ path: inout Path, _ a: CGPoint, _ b: CGPoint) {
        let dx = b.x - a.x, dy = b.y - a.y
        path.move(to: a)
        path.addQuadCurve(to: b, control: CGPoint(x: (a.x + b.x) / 2 - dy * 0.12, y: (a.y + b.y) / 2 + dx * 0.12))
    }
    func topic(_ id: Int) -> Topic? { topics.first { $0.id == id } }
    func color(_ cluster: Int) -> Color { colors[cluster] ?? .secondary }
    /// Scale of the map at zoom 1: the whole map fits the view with a margin.
    func fit(_ size: CGSize) -> CGFloat {
        min(size.width / max(bounds.width, 0.001), size.height / max(bounds.height, 0.001)) * 0.92
    }
    func transform(_ camera: MapCamera, _ size: CGSize) -> CGAffineTransform {
        let s = fit(size) * camera.zoom
        return CGAffineTransform(a: s, b: 0, c: 0, d: s, tx: size.width / 2 - bounds.midX * s + camera.pan.width, ty: size.height / 2 - bounds.midY * s + camera.pan.height)
    }
    /// The camera that puts a point of the map in the middle of the view at `zoom`.
    func centring(_ point: CGPoint, zoom: CGFloat, _ size: CGSize) -> MapCamera {
        let s = fit(size) * zoom
        return MapCamera(zoom: zoom, pan: CGSize(width: -(point.x - bounds.midX) * s, height: -(point.y - bounds.midY) * s))
    }
}

/// Where the map is looked at from: a zoom and a shift, in points.
struct MapCamera: Equatable {
    static let range: ClosedRange<CGFloat> = 0.4...12
    var zoom: CGFloat = 1
    var pan: CGSize = .zero
    /// Zoomed by `factor` with the point `anchor` (in the view) staying where it is.
    func zoomed(by factor: CGFloat, at anchor: CGPoint, in size: CGSize) -> MapCamera {
        let zoom = min(MapCamera.range.upperBound, max(MapCamera.range.lowerBound, self.zoom * factor))
        let k = zoom / self.zoom, ax = anchor.x - size.width / 2, ay = anchor.y - size.height / 2
        return MapCamera(zoom: zoom, pan: CGSize(width: ax - (ax - pan.width) * k, height: ay - (ay - pan.height) * k))
    }
}

/// The drawing itself. Animatable, so a focus or zoom button glides there instead of jumping;
/// a frame is batched paths (one per topic) plus one dot per note and a limited number of titles.
struct MapLayer: View, Animatable, Equatable {
    let map: MapData
    var camera: MapCamera
    let hover: Int?, focus: Int?, open: Int?
    let matches: Set<Int>?
    /// While the map is being dragged, scrolled or pinched, note titles wait until it stops.
    let moving: Bool
    var animatableData: AnimatablePair<CGFloat, AnimatablePair<CGFloat, CGFloat>> {
        get { AnimatablePair(camera.zoom, AnimatablePair(camera.pan.width, camera.pan.height)) }
        set { camera = MapCamera(zoom: newValue.first, pan: CGSize(width: newValue.second.first, height: newValue.second.second)) }
    }
    static let maxTitles = 150
    var body: some View {
        let layer = self
        return Canvas(rendersAsynchronously: true) { ctx, size in layer.draw(&ctx, size) }
    }
    func draw(_ ctx: inout GraphicsContext, _ size: CGSize) {
        // A refreshed map can arrive while the pointer is on a note of the old one.
        let hover = hover.flatMap { $0 < map.nodes.count ? $0 : nil }
        let matches = matches.map { $0.filter { $0 < map.nodes.count } }
        let t = map.transform(camera, size), s = t.a
        let detail = Double(min(1, max(0, (camera.zoom - 1.6) / 1.2)))
        let surface = Color(nsColor: .textBackgroundColor)
        let view = CGRect(origin: .zero, size: size).insetBy(dx: -60, dy: -30)
        let lit: Set<Int> = hover.map { Set(map.neighbours[$0] + [$0]) } ?? []
        // Something is picked out (a hovered note, notes found by name): the rest steps back.
        let quiet = hover != nil || matches != nil
        func picked(_ i: Int) -> Bool { lit.contains(i) || matches?.contains(i) == true }

        // Clouds: one soft glow per topic, brightest at its heart.
        for topic in map.topics where !topic.unlinked {
            let c = topic.centre.applying(t), r = topic.r * 1.15 * s
            guard r > 2, view.insetBy(dx: -r, dy: -r).contains(c) else { continue }
            let dim = (focus != nil && focus != topic.id) || quiet
            let strength = (dim ? 0.45 : 1) * (0.2 + 0.1 * (1 - detail))
            let color = map.color(topic.id)
            ctx.fill(Path(ellipseIn: CGRect(x: c.x - r, y: c.y - r, width: r * 2, height: r * 2)),
                     with: .radialGradient(Gradient(stops: [.init(color: color.opacity(strength), location: 0),
                                                           .init(color: color.opacity(strength * 0.4), location: 0.62),
                                                           .init(color: color.opacity(0), location: 1)]),
                                           center: c, startRadius: 0, endRadius: r))
        }

        // Topic names: zoomed out, a tag in the middle of each cloud; zoomed in, a quieter name
        // above it so the note titles inside stay readable. While something is picked out they
        // go under everything else, so they never cover a highlighted title.
        func topicNames(_ ctx: inout GraphicsContext) {
            for topic in map.topics where !topic.unlinked && !topic.label.isEmpty {
                let c = topic.centre.applying(t), r = topic.r * 1.15 * s
                guard view.insetBy(dx: -r - 120, dy: -r - 40).contains(c) else { continue }
                let dim = (focus != nil && focus != topic.id) || quiet
                let points = min(20, max(12, 10 + sqrt(Double(topic.size)) * 1.2))
                if detail < 1 {
                    let tag = ctx.resolve(Text(topic.label).font(.system(size: points, weight: .bold)).foregroundColor(.primary.opacity(dim ? 0.35 : 1)))
                    let fits = tag.measure(in: CGSize(width: max(160, r * 2.4), height: 200))
                    let box = CGRect(x: c.x - fits.width / 2 - 9, y: c.y - fits.height / 2 - 4, width: fits.width + 18, height: fits.height + 8)
                    ctx.drawLayer { layer in
                        layer.opacity = 1 - detail
                        let pill = Path(roundedRect: box, cornerRadius: box.height / 2)
                        layer.fill(pill, with: .color(surface.opacity(0.88)))
                        layer.stroke(pill, with: .color(map.color(topic.id).opacity(dim ? 0.25 : 0.85)), lineWidth: 1.5)
                        layer.draw(tag, in: box.insetBy(dx: 9, dy: 4))
                    }
                }
                if detail > 0 {
                    ctx.draw(Text(topic.label).font(.system(size: points, weight: .bold)).foregroundColor(.primary.opacity((dim ? 0.3 : 0.85) * detail)),
                             at: CGPoint(x: c.x, y: c.y - r - 2), anchor: .bottom)
                }
            }
        }
        if quiet { topicNames(&ctx) }

        // Links: the paths built at load, scaled into the view; widths stay in screen points.
        // Long links between topics step back as you zoom in, where they only cross the view.
        var links = ctx
        links.concatenate(t)
        let w = 1 / s, fade = quiet ? 0.3 : 1.0
        if let focus {
            if let path = map.acrossOf[focus] { links.stroke(path, with: .color(Color.secondary.opacity(0.22 * fade)), lineWidth: 0.8 * w) }
        } else {
            links.stroke(map.across, with: .color(Color.secondary.opacity(0.15 * fade * (1 - 0.55 * detail))), lineWidth: 0.7 * w)
        }
        for (cluster, path) in map.inner where focus == nil || focus == cluster {
            links.stroke(path, with: .color(map.color(cluster).opacity(0.34 * fade)), lineWidth: 0.9 * w)
        }
        if let h = hover {
            var path = Path()
            for j in map.neighbours[h] { MapData.curve(&path, map.nodes[h].point, map.nodes[j].point) }
            links.stroke(path, with: .color(map.color(map.nodes[h].cluster).opacity(0.65)), lineWidth: 1.3 * w)
        }

        // Notes: a dot each, with a surface ring so neighbours stay apart, and a halo on the hubs.
        let grow = 0.8 + 0.2 * min(camera.zoom, 3)
        var rings = Path(), halos: [Int: Path] = [:], dots: [Int: Path] = [:], faded: [Int: Path] = [:]
        for (i, n) in map.nodes.enumerated() {
            let p = n.point.applying(t)
            guard view.contains(p) else { continue }
            let r = n.radius * grow, rect = CGRect(x: p.x - r, y: p.y - r, width: r * 2, height: r * 2)
            let back = (focus != nil && n.cluster != focus) || (quiet && !picked(i))
            if map.hubs.contains(i) && !back { halos[n.cluster, default: Path()].addEllipse(in: rect.insetBy(dx: -r * 0.8, dy: -r * 0.8)) }
            rings.addEllipse(in: rect.insetBy(dx: -1.5, dy: -1.5))
            if back { faded[n.cluster, default: Path()].addEllipse(in: rect) } else { dots[n.cluster, default: Path()].addEllipse(in: rect) }
        }
        for (cluster, path) in halos { ctx.fill(path, with: .color(map.color(cluster).opacity(0.2))) }
        ctx.fill(rings, with: .color(surface))
        for (cluster, path) in faded { ctx.fill(path, with: .color(map.color(cluster).opacity(0.22))) }
        for (cluster, path) in dots { ctx.fill(path, with: .color(map.color(cluster))) }
        func ring(_ i: Int, _ color: Color, _ width: CGFloat, _ gap: CGFloat) {
            let n = map.nodes[i], p = n.point.applying(t), r = n.radius * grow + gap
            ctx.stroke(Path(ellipseIn: CGRect(x: p.x - r, y: p.y - r, width: r * 2, height: r * 2)), with: .color(color), lineWidth: width)
        }
        if let matches { for i in matches { ring(i, .primary.opacity(0.8), 1.2, 2.5) } }
        if let open, open < map.nodes.count { ring(open, .accentColor, 2.2, 3.5) }
        if let h = hover { ring(h, .primary, 1.5, 3) }

        // Note titles once zoomed in, and always for what is picked out. The most-linked notes are
        // named first, a title that would cover another is skipped, and only so many are drawn.
        if detail > 0 || quiet {
            var order: [Int] = []
            if let h = hover { order += map.neighbours[h].sorted { map.nodes[$0].degree > map.nodes[$1].degree }.prefix(30) }
            if let matches { order += map.byDegree.filter { matches.contains($0) } }
            if detail > 0 && !moving { order += map.byDegree }
            var placed: [CGRect] = [], seen: Set<Int> = [], drawn = 0
            if let h = hover {      // the card names the hovered note; keep its spot free
                let n = map.nodes[h], p = n.point.applying(t)
                placed.append(CGRect(x: p.x - 20, y: p.y - 20, width: 40, height: 40))
                seen.insert(h)
            }
            for i in order where seen.insert(i).inserted {
                let n = map.nodes[i], p = n.point.applying(t)
                guard view.contains(p), focus == nil || n.cluster == focus || picked(i) else { continue }
                let strong = picked(i)
                if quiet && !strong && moving { continue }
                let points: CGFloat = strong ? 11 : 10.5
                // An estimate is enough to keep titles apart and much cheaper than measuring each one.
                let width = CGFloat(n.title.count) * points * 0.55, height = points * 1.3
                let rect = CGRect(x: p.x - width / 2, y: p.y + n.radius * grow + 4, width: width, height: height)
                if placed.contains(where: { $0.intersects(rect) }) { continue }
                placed.append(rect.insetBy(dx: -3, dy: -1))
                ctx.draw(Text(n.title).font(.system(size: points, weight: strong ? .medium : .regular))
                            .foregroundColor(.primary.opacity(strong ? 1 : quiet ? 0.3 * detail : detail)),
                         at: CGPoint(x: p.x, y: rect.minY), anchor: .top)
                drawn += 1
                if drawn >= MapLayer.maxTitles { break }
            }
        }

        if !quiet { topicNames(&ctx) }
    }
}

/// Holds the scroll-wheel monitor, the handler of the current view (it changes with every
/// redraw) and where the pointer is. Not state: moving the pointer must not redraw anything.
final class MapScroll {
    var monitor: Any?
    var handle: ((NSEvent) -> Bool)?
    var pointer: CGPoint?
}

/// The map's canvas and everything the pointer does on it. Its own view, so hovering and dragging
/// redraw only the map, not the page around it.
struct MapCanvas: View {
    let map: MapData
    @Binding var camera: MapCamera
    let focus: Int?, open: Int?
    let matches: Set<Int>?
    let topicName: (Int) -> String
    let openNote: (Int) -> Void
    @State private var hover: Int? = nil
    @State private var livePan: CGSize = .zero
    @State private var liveZoom: CGFloat = 1
    @State private var anchor: CGPoint = .zero
    @State private var scrolling = false
    @State private var settle: DispatchWorkItem? = nil
    @State private var scroll = MapScroll()
    func shown(_ size: CGSize) -> MapCamera {
        var c = liveZoom == 1 ? camera : camera.zoomed(by: liveZoom, at: anchor, in: size)
        c.pan.width += livePan.width; c.pan.height += livePan.height
        return c
    }
    func nearest(_ location: CGPoint, _ size: CGSize) -> Int? {
        let t = map.transform(shown(size), size), grow = 0.8 + 0.2 * min(shown(size).zoom, 3)
        var best: (Int, CGFloat)? = nil
        for (i, n) in map.nodes.enumerated() {
            let p = n.point.applying(t), d = hypot(p.x - location.x, p.y - location.y)
            if d <= n.radius * grow + 6, d < (best?.1 ?? .infinity) { best = (i, d) }
        }
        return best?.0
    }
    /// Two fingers on a trackpad move the map; a mouse wheel, or ⌘ with two fingers, zooms
    /// around the pointer. Only while the pointer is over the map, so the page still scrolls elsewhere.
    func scrolled(_ e: NSEvent, _ size: CGSize) -> Bool {
        guard let at = scroll.pointer else { return false }
        if e.hasPreciseScrollingDeltas && !e.modifierFlags.contains(.command) {
            camera.pan.width += e.scrollingDeltaX; camera.pan.height += e.scrollingDeltaY
        } else {
            let away = e.scrollingDeltaY * (e.isDirectionInvertedFromDevice ? -1 : 1) * (e.hasPreciseScrollingDeltas ? 1 : 10)
            camera = camera.zoomed(by: exp(away * 0.01), at: at, in: size)
        }
        if hover != nil { hover = nil }
        if !scrolling { scrolling = true }
        settle?.cancel()
        let done = DispatchWorkItem { scrolling = false }
        settle = done
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.18, execute: done)
        return true
    }
    var body: some View {
        GeometryReader { geo in
            let size = geo.size
            let _ = { scroll.handle = { e in scrolled(e, size) } }()
            let moving = scrolling || livePan != .zero || liveZoom != 1
            MapLayer(map: map, camera: shown(size), hover: hover, focus: focus, open: open, matches: matches, moving: moving)
                .contentShape(Rectangle())
                .onContinuousHover { phase in
                    switch phase {
                    case .active(let location):
                        scroll.pointer = location
                        let found = moving ? nil : nearest(location, size)
                        if found != hover { hover = found }   // redraw only when the note under the pointer changes
                    case .ended:
                        scroll.pointer = nil
                        if hover != nil { hover = nil }
                    }
                }
                .simultaneousGesture(SpatialTapGesture().onEnded { value in
                    if let i = nearest(value.location, size) { openNote(i) }
                })
                .gesture(DragGesture(minimumDistance: 3).onChanged { livePan = $0.translation; if hover != nil { hover = nil } }.onEnded { v in
                    camera.pan.width += v.translation.width; camera.pan.height += v.translation.height; livePan = .zero
                })
                .simultaneousGesture(MagnifyGesture().onChanged { v in
                    if liveZoom == 1 { anchor = v.startLocation }
                    liveZoom = v.magnification
                }.onEnded { v in
                    camera = camera.zoomed(by: v.magnification, at: anchor, in: size); liveZoom = 1
                })
                .overlay(alignment: .topLeading) {
                    if let h = hover, h < map.nodes.count {
                        let n = map.nodes[h], p = n.point.applying(map.transform(shown(size), size))
                        MapCard(node: n, topic: topicName(n.cluster), color: map.color(n.cluster))
                            .frame(width: 250, alignment: .leading)
                            .offset(x: min(max(8, p.x + 16), size.width - 258), y: p.y > size.height - 120 ? p.y - 110 : p.y + 14)
                            .allowsHitTesting(false)
                    }
                }
        }
        .onChange(of: map.id) { hover = nil; livePan = .zero; liveZoom = 1 }
        .onAppear {
            scroll.monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [scroll] e in scroll.handle?(e) == true ? nil : e }
        }
        .onDisappear { if let m = scroll.monitor { NSEvent.removeMonitor(m) }; scroll.monitor = nil; scroll.handle = nil }
    }
}

/// What the pointer is on: the note's title, where it sits and how linked it is.
struct MapCard: View {
    let node: MapData.Node, topic: String, color: Color
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Circle().fill(color).frame(width: 8, height: 8)
                Text(topic).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Text(node.title).font(.callout.weight(.semibold)).lineLimit(2).fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 6) {
                if !node.type.isEmpty { Text(metaValue(node.type)) }
                Text(node.folder.isEmpty ? T("Main folder", "Ana klasör") : node.folder + "/").lineLimit(1).truncationMode(.middle)
            }.font(.caption).foregroundStyle(.secondary)
            Text(T("\(Int(node.degree)) links · click to open", "\(Int(node.degree)) bağlantı · açmak için tıkla")).font(.caption2).foregroundStyle(.tertiary)
        }
        .padding(10)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 9))
        .overlay(RoundedRectangle(cornerRadius: 9).stroke(Color.secondary.opacity(0.2)))
        .shadow(color: .black.opacity(0.12), radius: 6, y: 2)
    }
}

/// The topic list beside the map. Equatable, so moving the map does not rebuild it.
struct MapLegend: View, Equatable {
    let topics: [MapData.Topic]
    let focus: Int?
    let pick: (Int) -> Void
    let reset: () -> Void
    static func == (a: MapLegend, b: MapLegend) -> Bool { a.topics == b.topics && a.focus == b.focus }
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 2) {
                Text(T("Topics", "Konular")).font(.headline).padding(.bottom, 6)
                ForEach(topics, id: \.id) { t in
                    Button { pick(t.id) } label: {
                        HStack(spacing: 8) {
                            Circle().fill(topicColor(t.slot)).frame(width: 10, height: 10)
                            Text(t.unlinked ? T("Not indexed yet", "Henüz indekslenmedi") : t.label).lineLimit(2).multilineTextAlignment(.leading)
                            Spacer(minLength: 4)
                            Text("\(t.size)").monospacedDigit().foregroundStyle(.secondary)
                        }.padding(.vertical, 4).padding(.horizontal, 6).contentShape(Rectangle())
                        .background(RoundedRectangle(cornerRadius: 6).fill(focus == t.id ? Color.accentColor.opacity(0.12) : .clear))
                    }.buttonStyle(.plain).font(.callout)
                }
                if focus != nil {
                    Button(T("Show all topics", "Tüm konuları göster")) { reset() }.buttonStyle(.link).font(.caption).padding(.top, 6)
                }
            }.padding(.leading, 14)
        }
    }
}

/// Every note as a dot, notes about the same thing pulled into topic clouds. Zoomed out the clouds and
/// their names show what the vault is about; zooming in brings out the note titles.
/// Topics come from the meaning of the notes (the search index's vectors); the lines drawn
/// are the links, [[wiki links]] and Markdown links alike. Any connected notes folder can be
/// shown, a GitHub knowledge base too. The map is still unless asked: hovering lights a note
/// and its links and fades the rest, and only picking a topic, a found note or a zoom button
/// moves the view, gliding there.
struct GraphView: View {
    @ObservedObject var model: Model
    @State private var map = MapData()
    @State private var folders: [String]? = nil
    @State private var loading = false
    @State private var camera = MapCamera()
    @State private var focus: Int? = nil
    @State private var find = ""
    @State private var canvasSize = CGSize(width: 800, height: 600)
    /// The folder shown: the one picked here, else the one open on the Notes page.
    var source: String { model.graphSource.isEmpty ? model.vaultSource : model.graphSource }
    var key: String { source + "|" + (folders ?? []).joined(separator: ",") }
    var matches: Set<Int>? {
        let q = find.lowercased().trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return nil }
        return Set(map.search.indices.filter { map.search[$0].contains(q) })
    }
    var body: some View {
        let matches = matches
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(T("Map of your notes", "Notlarının haritası")).font(.title2.bold())
                    Text(T("Each dot is a note; notes about the same thing gather into topics, lines are links. Move with two fingers, zoom by pinching or with ⌘, click a note to open it.",
                           "Her nokta bir not; aynı şeyden bahseden notlar konulara toplanır, çizgiler linklerdir. İki parmakla kaydır, kıstırarak ya da ⌘ ile yakınlaş, açmak için nota tıkla."))
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
                if loading { ProgressView().controlSize(.small) }
                Button { zoom(by: 1.5) } label: { Image(systemName: "plus.magnifyingglass") }.help(T("Zoom in", "Yakınlaş"))
                Button { zoom(by: 1 / 1.5) } label: { Image(systemName: "minus.magnifyingglass") }.help(T("Zoom out", "Uzaklaş"))
                Button { reset() } label: { Image(systemName: "arrow.up.left.and.down.right.magnifyingglass") }.help(T("Show everything", "Tümünü göster"))
            }.padding([.horizontal, .top], 20).padding(.bottom, 10)
            HStack(spacing: 10) {
                if model.browsableSources.count > 1 {
                    Picker(T("Notes folder", "Not klasörü"), selection: Binding(get: { source }, set: { pick($0) })) {
                        ForEach(model.browsableSources.indices, id: \.self) { i in
                            Text(model.sourceLabel(model.browsableSources[i])).tag(str(model.browsableSources[i], "source_id"))
                        }
                    }.labelsHidden().fixedSize().help(T("Which connected notes folder to map", "Hangi bağlı not klasörünün haritası"))
                }
                TextField(T("Find a note", "Not bul"), text: $find).textFieldStyle(.roundedBorder).frame(maxWidth: 220)
                    .onSubmit { flyToMatch() }
                if let matches {
                    Text(matches.isEmpty ? T("No match", "Eşleşme yok") : T("\(matches.count) found · ↩ to go", "\(matches.count) not · gitmek için ↩")).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                if !map.semantic {
                    Text(T("Meaning search is off, so these groups follow shared words.", "Anlam araması kapalı; gruplar ortak kelimelere göre.")).font(.caption).foregroundStyle(.secondary)
                }
                if map.truncated {
                    Text(T("Showing the most-linked notes only.", "Yalnızca en çok bağlantılı notlar gösteriliyor.")).font(.caption).foregroundStyle(.secondary)
                }
                Text(T("\(map.nodes.count) notes · \(map.edges.count) links", "\(map.nodes.count) not · \(map.edges.count) bağlantı")).font(.caption).foregroundStyle(.secondary)
            }.padding(.horizontal, 20).padding(.bottom, 8)
            if map.available.count > 1 {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        Text(T("Folders:", "Klasörler:")).font(.caption).foregroundStyle(.secondary)
                        ForEach(map.available, id: \.self) { f in
                            Toggle(f.isEmpty ? T("(top level)", "(en üst)") : f + "/", isOn: Binding(get: { map.folders.contains(f) }, set: { value in
                                var current = Set(map.folders)
                                if value { current.insert(f) } else { current.remove(f) }
                                guard !current.isEmpty else { return }
                                folders = current.sorted(); load()
                            })).toggleStyle(.button).controlSize(.small)
                        }
                    }
                }.padding(.horizontal, 20).padding(.bottom, 8)
            }
            HStack(alignment: .top, spacing: 0) {
                MapCanvas(map: map, camera: $camera, focus: focus, open: openIndex, matches: matches,
                          topicName: { id in map.topic(id).map { $0.unlinked ? T("Not indexed yet", "Henüz indekslenmedi") : $0.label } ?? "" },
                          openNote: { i in model.openNote(map.nodes[i].path, source: map.sourceId.isEmpty ? source : map.sourceId) })
                    .background(GeometryReader { geo in Color(nsColor: .textBackgroundColor).onAppear { canvasSize = geo.size }.onChange(of: geo.size) { canvasSize = geo.size } })
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                    .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.secondary.opacity(0.2)))
                    .overlay {
                        if map.nodes.isEmpty && !loading {
                            Text(T("No notes to show in these folders.", "Bu klasörlerde gösterilecek not yok.")).foregroundStyle(.secondary)
                        }
                    }
                MapLegend(topics: map.topics, focus: focus, pick: { focusOn($0) }, reset: { reset() }).equatable().frame(width: 220)
            }.padding(.horizontal, 20).padding(.bottom, 16)
        }
        .onAppear { load() }
        .onChange(of: model.vaultSource) { if model.graphSource.isEmpty { folders = nil; load() } }   // another source has its own folders
    }
    /// The note open on the Notes page, ringed on the map when it is on it.
    var openIndex: Int? {
        let path = str(model.note, "path", "")
        guard !path.isEmpty, str(model.note, "source_id", model.vaultSource) == map.sourceId else { return nil }
        return map.indexOf[path]
    }
    func pick(_ sid: String) {
        guard sid != source else { return }
        model.graphSource = sid; folders = nil; find = ""; load()
    }
    func glide(_ change: () -> Void) { withAnimation(.smooth(duration: 0.45)) { change() } }
    func zoom(by factor: CGFloat) {
        glide { camera = camera.zoomed(by: factor, at: CGPoint(x: canvasSize.width / 2, y: canvasSize.height / 2), in: canvasSize) }
    }
    func reset() { glide { camera = MapCamera(); focus = nil } }
    /// Centres a topic and zooms until it fills most of the view.
    func focusOn(_ id: Int) {
        guard focus != id, let t = map.topic(id) else { reset(); return }
        let b = map.bounds
        glide {
            focus = id
            camera = map.centring(t.centre, zoom: min(8, max(1, min(b.width, b.height) / max(t.r * 2.6, 0.001))), canvasSize)
        }
    }
    /// The most-linked note whose title matches, brought to the middle.
    func flyToMatch() {
        guard let matches, let best = map.byDegree.first(where: { matches.contains($0) }) else { return }
        glide { focus = nil; camera = map.centring(map.nodes[best].point, zoom: max(camera.zoom, 3.2), canvasSize) }
    }
    /// Shows the map from this session's cache at once and asks the core again only when the
    /// cached one is older than half a minute; an unchanged answer leaves the view as it is.
    func load() {
        let sid = source, k = key
        if let cached = model.maps[k] {
            if cached.data != map { show(cached.data) }
            if Date().timeIntervalSince(cached.at) < 30 { return }
        }
        var fields: [String: Any] = sid.isEmpty ? [:] : ["source_id": sid]
        if let folders { fields["folders"] = folders }
        loading = true
        model.request("vault_graph", fields, clearError: false, quiet: true, orElse: { e in
            loading = false
            if model.maps[k] == nil { model.error = e.localizedDescription }
        }) { value in
            loading = false
            let raw = NSDictionary(dictionary: value)
            if let cached = model.maps[k], cached.raw.isEqual(raw) {
                model.maps[k] = (cached.data, raw, Date())
                return
            }
            let data = MapData(value)
            model.maps[k] = (data, raw, Date())
            if k == key { show(data) }      // the owner may have moved on to another folder meanwhile
        }
    }
    func show(_ data: MapData) {
        let moved = data.sourceId != map.sourceId || data.folders != map.folders
        map = data
        if moved || map.nodes.isEmpty { camera = MapCamera(); focus = nil }
        if let f = focus, data.topic(f) == nil { focus = nil }
    }
}

// MARK: - Carry Meet
// A meeting is recorded from the microphone and, on macOS 14.2+, the system audio (the other
// side of a call, also in headphones), and transcribed live on this Mac by Apple's on-device
// recognizer. Each side is also written to a temporary WAV file in the workspace. At Stop the
// transcript and that folder go to carry.meet, which saves the note at once; in the background
// Whisper transcribes the audio again on this Mac, the audio is deleted, and the owner's
// connected assistant summarises the meeting.

/// One line of a meeting transcript: who spoke ("me" is the microphone, "others" the system
/// audio), seconds from the start of the recording, and what the recognizer heard.
struct Utterance { let start: Double; let speaker: String; let text: String }

/// Any PCM buffer as 16 kHz mono Float32, the smallest stream the recognizer takes.
final class MonoConverter {
    static let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
    private var converter: AVAudioConverter?
    private var input: AVAudioFormat?
    func convert(_ buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        if input != buffer.format { converter = AVAudioConverter(from: buffer.format, to: Self.format); input = buffer.format }
        guard let converter else { return nil }
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * Self.format.sampleRate / buffer.format.sampleRate) + 32
        guard let out = AVAudioPCMBuffer(pcmFormat: Self.format, frameCapacity: capacity) else { return nil }
        var fed = false
        var error: NSError?
        converter.convert(to: out, error: &error) { _, status in
            if fed { status.pointee = .noDataNow; return nil }
            fed = true; status.pointee = .haveData; return buffer
        }
        return error == nil && out.frameLength > 0 ? out : nil
    }
}

/// One side of a meeting as a temporary 16 kHz mono 16-bit WAV for Whisper. A gap (the
/// microphone restarting, the call audio rebuilt) is filled with silence, so both sides keep
/// the recording's clock. Writes run on their own queue, off the capture thread.
final class AudioTrack {
    static let rate = 16_000.0
    private var file: AVAudioFile?
    private let origin: Date
    private var written: AVAudioFramePosition = 0
    private let queue = DispatchQueue(label: "carry.meet.track", qos: .utility)
    init?(url: URL, origin: Date) {
        let settings: [String: Any] = [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: Self.rate, AVNumberOfChannelsKey: 1,
                                       AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false]
        guard let file = try? AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false) else { return nil }
        self.file = file; self.origin = origin
    }
    func write(_ mono: AVAudioPCMBuffer) {
        // Where the buffer belongs on the recording's clock: it ends now.
        let due = AVAudioFramePosition(Date().timeIntervalSince(origin) * Self.rate) - AVAudioFramePosition(mono.frameLength)
        queue.async {
            guard let file = self.file else { return }
            while due - self.written > AVAudioFramePosition(Self.rate / 2) {
                let n = AVAudioFrameCount(min(due - self.written, AVAudioFramePosition(Self.rate)))
                guard let gap = AVAudioPCMBuffer(pcmFormat: MonoConverter.format, frameCapacity: n), let data = gap.floatChannelData else { break }
                gap.frameLength = n
                memset(data[0], 0, Int(n) * MemoryLayout<Float>.size)
                guard (try? file.write(from: gap)) != nil else { return }
                self.written += AVAudioFramePosition(n)
            }
            if (try? file.write(from: mono)) != nil { self.written += AVAudioFramePosition(mono.frameLength) }
        }
    }
    /// Waits for the last writes and closes the file.
    func close() { queue.sync { file = nil } }
}

/// On-device speech recognition for one audio source. One recognition task is unreliable past
/// about a minute, so a new request starts at the first sentence end after 45 s (at the latest
/// at 58 s, mid-sentence). Words are split into utterances at pauses.
final class SpeechStream: @unchecked Sendable {  // requests and results are behind `lock`
    let speaker: String
    private let recognizer: SFSpeechRecognizer
    private let lock = NSLock()
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var current: Kept?
    private var live: [Kept] = []  // requests whose final result has not come yet
    private var timer: Timer?
    private var origin = Date()
    private var finals: [Utterance] = []
    private var partialText = ""
    private let converter = MonoConverter()
    /// Where this side's audio is kept for Whisper until the meeting is transcribed again.
    var track: AudioTrack?
    /// Called once when macOS refuses recognition because Siri and Dictation are off.
    var onUnavailable: (() -> Void)?
    private var refused = false
    static let turnSeconds: TimeInterval = 45
    static let longestSeconds: TimeInterval = 58
    static let pause: TimeInterval = 1.5

    init?(speaker: String, locale: String) {
        guard let r = SFSpeechRecognizer(locale: Locale(identifier: locale)), r.supportsOnDeviceRecognition else { return nil }
        self.speaker = speaker; recognizer = r
    }
    private func locked<T>(_ body: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return body() }
    var utterances: [Utterance] { locked { finals } }
    var partial: String { locked { partialText } }
    private var busy: Bool { locked { live.contains { !$0.done } } }

    func start(origin: Date) {
        self.origin = origin
        begin()
        let t = Timer(timeInterval: 2, repeats: true) { [weak self] _ in
            guard let self, let old = self.locked({ self.current }), Date().timeIntervalSince(old.started) > Self.longestSeconds else { return }
            self.rotate(from: old)
        }
        RunLoop.main.add(t, forMode: .common)
        locked { timer = t }
    }
    /// Called from the capture thread: convert and hand over, nothing heavier.
    func append(_ buffer: AVAudioPCMBuffer) {
        guard let mono = converter.convert(buffer) else { return }
        locked { request }?.append(mono)
        track?.write(mono)
    }
    /// One request: what it has kept (in its own time), the sentence being heard, and whether
    /// its final result has come.
    private final class Kept {
        let started = Date()
        var end = -1.0, text = "", partial = "", heard: Double? = nil, done = false
    }
    private func keep(_ text: String, at start: Double) {
        finals.append(Utterance(start: start, speaker: speaker, text: text))
        finals.sort { $0.start < $1.start }
    }
    /// Whether most words of `part` are in `text`: the sentence being heard came back final.
    static func covered(_ part: String, by text: String) -> Bool {
        let words = Set(text.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }))
        let heard = part.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber })
        return !heard.isEmpty && Double(heard.filter(words.contains).count) >= 0.5 * Double(heard.count)
    }
    private func begin() {
        let r = SFSpeechAudioBufferRecognitionRequest()
        r.shouldReportPartialResults = true
        r.requiresOnDeviceRecognition = true
        r.addsPunctuation = true
        r.taskHint = .dictation
        let offset = Date().timeIntervalSince(origin)
        let kept = Kept()
        // The on-device recognizer starts over after every pause: the request's final result
        // holds only the last sentence. Each sentence ends with a result whose words carry
        // their times; that one is kept, and words before what is already kept are skipped.
        // A sentence cut off by a new request or by Stop may never come back final: what was
        // heard of it is kept, at the time it was first heard.
        let task = recognizer.recognitionTask(with: r) { [weak self] result, error in
            guard let self else { return }
            if let e = error as NSError?, e.domain == "kLSRErrorDomain", e.code == 201, !self.refused {
                self.refused = true; self.onUnavailable?()
            }
            let turn: Bool = self.locked {
                let now = Date().timeIntervalSince(self.origin)
                let ending = error != nil || result?.isFinal == true
                defer { if ending { kept.done = true } }
                var timed = false
                if let result {
                    let t = result.bestTranscription
                    timed = t.segments.contains { $0.duration > 0 }
                    if kept.heard == nil { kept.heard = now }
                    if timed {
                        for u in Self.split(t, offset: offset, speaker: self.speaker, after: kept.end) { self.keep(u.text, at: u.start) }
                        kept.end = max(kept.end, t.segments.map { $0.timestamp + $0.duration }.max() ?? kept.end)
                        if Self.covered(kept.partial, by: t.formattedString) { kept.partial = "" }
                        kept.text = t.formattedString; kept.heard = nil
                    } else if result.isFinal, !t.formattedString.isEmpty, t.formattedString != kept.text {
                        self.keep(t.formattedString, at: kept.heard ?? now)
                        kept.partial = ""
                    } else if !result.isFinal {
                        kept.partial = t.formattedString
                    }
                }
                if ending && !kept.partial.isEmpty { self.keep(kept.partial, at: kept.heard ?? now); kept.partial = "" }
                if self.current === kept { self.partialText = timed || ending ? "" : kept.partial }
                // A request the recognizer ended itself (an error after a silence, say) hears
                // nothing more: a new one takes over at once instead of at the 58 s turn.
                if ending && self.current === kept && !self.refused && Date().timeIntervalSince(kept.started) > 1 { return true }
                return timed && self.current === kept && Date().timeIntervalSince(kept.started) > Self.turnSeconds
            }
            if turn { DispatchQueue.main.async { self.rotate(from: kept) } }
        }
        _ = task
        locked { request = r; current = kept; live.removeAll { $0.done }; live.append(kept) }
    }
    /// A new request takes over the audio; the old one is ended and delivers its final result.
    private func rotate(from old: Kept) {
        let ended: SFSpeechAudioBufferRecognitionRequest? = locked { current === old ? request : nil }
        guard let ended else { return }
        begin()
        ended.endAudio()
    }
    /// The words after `after` (seconds into the request) as utterances, split at pauses.
    static func split(_ t: SFTranscription, offset: Double, speaker: String, after: Double = -1) -> [Utterance] {
        var out: [Utterance] = []
        var words: [String] = [], start = 0.0, end = 0.0
        for s in t.segments where s.timestamp > after - 0.01 {
            if !words.isEmpty && s.timestamp - end > pause {
                out.append(Utterance(start: offset + start, speaker: speaker, text: words.joined(separator: " ")))
                words = []
            }
            if words.isEmpty { start = s.timestamp }
            words.append(s.substring); end = s.timestamp + s.duration
        }
        if !words.isEmpty { out.append(Utterance(start: offset + start, speaker: speaker, text: words.joined(separator: " "))) }
        return out
    }
    private func stopTimer() { locked { defer { timer = nil }; return timer }?.invalidate() }
    /// Ends the last request and waits up to eight seconds for every final result.
    func finish() async {
        DispatchQueue.main.async { self.stopTimer() }  // a Timer is invalidated on the thread it runs on
        let r: SFSpeechAudioBufferRecognitionRequest? = locked { defer { request = nil; current = nil; partialText = "" }; return request }
        r?.endAudio()
        for _ in 0..<80 {
            if !busy { break }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        // A final result that never came: keep what was heard of its sentence.
        locked { for k in live where !k.done && !k.partial.isEmpty { keep(k.partial, at: k.heard ?? Date().timeIntervalSince(origin)); k.partial = "" } }
    }
}

/// The default microphone through AVAudioEngine; restarts itself when the input device changes
/// and says so when it cannot (`onLost`).
final class MicCapture {
    private let engine = AVAudioEngine()
    private var observer: NSObjectProtocol?
    var onBuffer: ((AVAudioPCMBuffer) -> Void)?
    var onLost: (() -> Void)?
    func start() throws {
        let input = engine.inputNode
        input.removeTap(onBus: 0)
        input.installTap(onBus: 0, bufferSize: 4096, format: input.outputFormat(forBus: 0)) { [weak self] buffer, _ in self?.onBuffer?(buffer) }
        engine.prepare()
        try engine.start()
        if observer == nil {
            observer = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main) { [weak self] _ in
                guard let self else { return }
                self.engine.stop(); self.restart(attempt: 1)
            }
        }
    }
    /// A new device can take a moment to come up: try again for five seconds.
    private func restart(attempt: Int) {
        guard observer != nil else { return }  // stopped meanwhile
        do { try start() } catch {
            guard attempt < 5 else { onLost?(); return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in self?.restart(attempt: attempt + 1) }
        }
    }
    func stop() {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        engine.inputNode.removeTap(onBus: 0); engine.stop()
    }
}

struct AudioError: LocalizedError {
    let what: String; let status: OSStatus
    var errorDescription: String? { "\(what) (\(status))" }
}

func audioProperty<T>(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector, _ value: inout T) -> OSStatus {
    var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    var size = UInt32(MemoryLayout<T>.size)
    return withUnsafeMutablePointer(to: &value) { AudioObjectGetPropertyData(object, &address, 0, nil, &size, $0) }
}

func audioObjects(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> [AudioObjectID] {
    var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(object, &address, 0, nil, &size) == noErr, size > 0 else { return [] }
    var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
    guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, &ids) == noErr else { return [] }
    return ids
}

/// Everything this Mac plays, through a Core Audio process tap (macOS 14.2+): a private
/// aggregate device around the tap, read by an IO block. macOS asks once for system audio
/// recording. When the output device changes (headphones in or out) or its sample rate does
/// (AirPods drop to 24 kHz once a call opens their microphone) the tap is built again;
/// `onLost` says when it cannot be.
@available(macOS 14.2, *)
final class SystemAudioCapture {
    private var tap = AudioObjectID(kAudioObjectUnknown)
    private var aggregate = AudioObjectID(kAudioObjectUnknown)
    private var clock = AudioObjectID(kAudioObjectUnknown), rate: Float64 = 0  // the output device the aggregate runs on, and its rate
    private var proc: AudioDeviceIOProcID?
    private let queue = DispatchQueue(label: "carry.meet.system", qos: .userInitiated)
    private var listener: AudioObjectPropertyListenerBlock?
    private static let outputs = [kAudioHardwarePropertyDefaultOutputDevice, kAudioHardwarePropertyDefaultSystemOutputDevice]
    private static let rateAddress = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyNominalSampleRate, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    var onBuffer: ((AVAudioPCMBuffer) -> Void)?
    var onLost: (() -> Void)?

    func start() throws {
        guard listener == nil else { return }
        listener = { [weak self] _, _ in
            guard let self, self.listener != nil, self.stale else { return }
            self.teardown()
            do { try self.build() } catch { self.onLost?() }
        }
        do { try build() } catch { listener = nil; throw error }
        for selector in Self.outputs {
            var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
            AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, .main, listener!)
        }
    }
    /// Whether the system output, or its sample rate, is no longer the one the tap was built on.
    private var stale: Bool {
        var output = AudioObjectID(kAudioObjectUnknown), now: Float64 = 0
        guard audioProperty(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultSystemOutputDevice, &output) == noErr,
              audioProperty(output, kAudioDevicePropertyNominalSampleRate, &now) == noErr else { return true }
        return output != clock || now != rate
    }
    private func build() throws {
        let description = CATapDescription(stereoGlobalTapButExcludeProcesses: [])
        description.uuid = UUID()
        description.muteBehavior = .unmuted
        description.isPrivate = true
        description.name = "Carry Meet"
        var status = AudioHardwareCreateProcessTap(description, &tap)
        guard status == noErr else { throw AudioError(what: "process tap", status: status) }
        var output = AudioObjectID(kAudioObjectUnknown)
        status = audioProperty(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultSystemOutputDevice, &output)
        var uid: CFString = "" as CFString
        if status == noErr { status = audioProperty(output, kAudioDevicePropertyDeviceUID, &uid) }
        guard status == noErr else { teardown(); throw AudioError(what: "output device", status: status) }
        if let listener {
            var address = Self.rateAddress
            _ = audioProperty(output, kAudioDevicePropertyNominalSampleRate, &rate)
            if AudioObjectAddPropertyListenerBlock(output, &address, .main, listener) == noErr { clock = output }
        }
        let settings: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Carry Meet",
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceMainSubDeviceKey: uid as String,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: uid as String]],
            kAudioAggregateDeviceTapListKey: [[kAudioSubTapDriftCompensationKey: true, kAudioSubTapUIDKey: description.uuid.uuidString]],
        ]
        status = AudioHardwareCreateAggregateDevice(settings as CFDictionary, &aggregate)
        guard status == noErr else { teardown(); throw AudioError(what: "aggregate device", status: status) }
        var stream = AudioStreamBasicDescription()
        status = audioProperty(tap, kAudioTapPropertyFormat, &stream)
        // The IO block runs at the aggregate's rate. Taken from the tap alone, a call on AirPods
        // (24 kHz) came out at twice its speed, half of each second silence (measured 15 Oct).
        var running: Float64 = 0
        if status == noErr, audioProperty(aggregate, kAudioDevicePropertyNominalSampleRate, &running) == noErr, running > 0 { stream.mSampleRate = running }
        guard status == noErr, let format = AVAudioFormat(streamDescription: &stream) else { teardown(); throw AudioError(what: "tap format", status: status) }
        status = AudioDeviceCreateIOProcIDWithBlock(&proc, aggregate, queue) { [weak self] _, input, _, _, _ in
            guard let self, let copy = Self.copy(input, format) else { return }
            self.onBuffer?(copy)
        }
        guard status == noErr else { teardown(); throw AudioError(what: "io proc", status: status) }
        status = AudioDeviceStart(aggregate, proc)
        guard status == noErr else { teardown(); throw AudioError(what: "device start", status: status) }
    }
    /// The IO block's buffers live only during the call: copy them out.
    private static func copy(_ list: UnsafePointer<AudioBufferList>, _ format: AVAudioFormat) -> AVAudioPCMBuffer? {
        let source = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: list))
        guard let first = source.first, first.mDataByteSize > 0 else { return nil }
        let frames = first.mDataByteSize / max(format.streamDescription.pointee.mBytesPerFrame, 1)
        guard frames > 0, let out = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else { return nil }
        out.frameLength = frames
        let target = UnsafeMutableAudioBufferListPointer(out.mutableAudioBufferList)
        for (i, buffer) in source.enumerated() where i < target.count {
            guard let from = buffer.mData, let to = target[i].mData else { continue }
            memcpy(to, from, Int(min(buffer.mDataByteSize, target[i].mDataByteSize)))
        }
        return out
    }
    func stop() {
        if let listener {
            for selector in Self.outputs {
                var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
                AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, .main, listener)
            }
        }
        teardown()
        listener = nil
    }
    private func teardown() {
        if clock != kAudioObjectUnknown, let listener {
            var address = Self.rateAddress
            AudioObjectRemovePropertyListenerBlock(clock, &address, .main, listener)
        }
        clock = AudioObjectID(kAudioObjectUnknown); rate = 0
        if aggregate != kAudioObjectUnknown {
            if let proc { AudioDeviceStop(aggregate, proc); AudioDeviceDestroyIOProcID(aggregate, proc) }
            AudioHardwareDestroyAggregateDevice(aggregate)
        }
        if tap != kAudioObjectUnknown { AudioHardwareDestroyProcessTap(tap) }
        proc = nil; aggregate = AudioObjectID(kAudioObjectUnknown); tap = AudioObjectID(kAudioObjectUnknown)
    }
}

/// Which other apps have the microphone open: Core Audio's process list on macOS 14.2+ (bundle
/// IDs), else whether the default input device runs at all.
enum MicUsers {
    static func current() -> [String] {
        let me = ProcessInfo.processInfo.processIdentifier
        if #available(macOS 14.2, *) {
            return audioObjects(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyProcessObjectList).compactMap { p in
                var running: UInt32 = 0, pid: pid_t = 0
                var bundle: CFString = "" as CFString
                guard audioProperty(p, kAudioProcessPropertyIsRunningInput, &running) == noErr, running != 0,
                      audioProperty(p, kAudioProcessPropertyPID, &pid) == noErr, pid != me else { return nil }
                _ = audioProperty(p, kAudioProcessPropertyBundleID, &bundle)
                return (bundle as String).isEmpty ? "pid:\(pid)" : bundle as String
            }
        }
        var device = AudioObjectID(kAudioObjectUnknown), running: UInt32 = 0
        guard audioProperty(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultInputDevice, &device) == noErr,
              audioProperty(device, kAudioDevicePropertyDeviceIsRunningSomewhere, &running) == noErr else { return [] }
        return running != 0 ? ["input"] : []
    }
    /// "Zoom", "Google Chrome": a helper's bundle ID (com.google.Chrome.helper) names its app.
    static func appName(_ id: String) -> String? {
        var parts = id.split(separator: ".").map(String.init)
        while parts.count >= 2 {
            if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: parts.joined(separator: ".")) {
                // A helper inside an app (Teams' "ModuleHost") is named by the app around it.
                let components = url.pathComponents
                let outer = components.firstIndex { $0.hasSuffix(".app") }.map { NSString.path(withComponents: Array(components[...$0])) } ?? url.path
                return FileManager.default.displayName(atPath: outer).replacingOccurrences(of: ".app", with: "")
            }
            parts.removeLast()
        }
        return nil
    }
}

func clock(_ seconds: Double) -> String {
    let s = Int(seconds)
    return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60) : String(format: "%02d:%02d", s / 60, s % 60)
}

/// Notifications for Carry Meet: "a meeting started, record it?", "did it end?", "summary ready".
enum MeetingNotice {
    /// Notifications need an app bundle; a bare binary has none and would crash here.
    static var available: Bool { Bundle.main.bundleIdentifier != nil }
    static func setUp(_ delegate: UNUserNotificationCenterDelegate) {
        guard available else { return }
        let center = UNUserNotificationCenter.current()
        center.delegate = delegate
        center.setNotificationCategories([
            UNNotificationCategory(identifier: "meeting.start", actions: [UNNotificationAction(identifier: "start", title: T("Start recording", "Kaydı başlat"))], intentIdentifiers: []),
            UNNotificationCategory(identifier: "meeting.end", actions: [UNNotificationAction(identifier: "stop", title: T("Stop recording", "Kaydı durdur"))], intentIdentifiers: []),
        ])
    }
    static func post(_ id: String, _ title: String, _ body: String, category: String? = nil) {
        guard available else { return }
        let center = UNUserNotificationCenter.current()
        center.requestAuthorization(options: [.alert, .sound]) { granted, _ in
            guard granted else { return }
            let content = UNMutableNotificationContent()
            content.title = title; content.body = body
            if let category { content.categoryIdentifier = category }
            center.add(UNNotificationRequest(identifier: id, content: content, trigger: nil))
        }
    }
}

/// Opens Carry's window from the menu bar or a notification; the label view hands over the action.
@MainActor enum MainWindow {
    static var open: OpenWindowAction?
    static func show() {
        if let w = NSApp.windows.first(where: { $0.identifier?.rawValue.hasPrefix("main") == true && ($0.isVisible || $0.isMiniaturized) }) {
            w.deminiaturize(nil); w.makeKeyAndOrderFront(nil)
        } else { open?(id: "main") }
        NSApp.activate(ignoringOtherApps: true)
    }
}

/// Carry stays in the menu bar and watches for meetings unless the owner turns it off.
var meetingMenuBar: Bool { UserDefaults.standard.object(forKey: "meetingMenuBar") as? Bool ?? true }

@MainActor final class MeetingRecorder: ObservableObject {
    static let shared = MeetingRecorder()
    @Published private(set) var recording = false
    @Published private(set) var saving = false
    @Published private(set) var elapsed: Double = 0
    @Published private(set) var lines: [Utterance] = []
    @Published private(set) var partials: [Utterance] = []
    @Published private(set) var hearsSystem = false
    @Published private(set) var unsaved: [String: Any]? = nil
    @Published var title = ""
    @Published var problem = ""
    @Published var problemSettings = ""
    @Published var notice = ""
    @Published var openMeetings = 0  // bumped to bring the Meetings page forward
    @Published var changed = 0       // bumped when a meeting was saved or its summary finished
    private var started = Date()
    private var mic: MicCapture?
    private var system: AnyObject?
    private var streams: [SpeechStream] = []
    private var audio: URL?  // this meeting's WAV files, until carry.meet has transcribed them again
    private var timer: Timer?
    private var summaries: [String: String] = [:]  // path: title, while the summary runs
    private var poll: Timer?
    private var journaled = -1  // lines in the journal, written every 10 s while they change
    private var savedWaiters: [() -> Void] = []
    static let journalName = "transcript.json"
    var workspace: String { ProcessInfo.processInfo.environment["CARRY_DESKTOP_WORKSPACE"] ?? UserDefaults.standard.string(forKey: "workspace") ?? "" }
    static var locale: String { UserDefaults.standard.string(forKey: "meetingLocale") ?? (Lang.code == "tr" ? "tr-TR" : "en-US") }

    private var suggested = ""  // the title the recording started with, before anyone typed
    func start(title: String? = nil) {
        guard !recording, !saving else { return }
        problem = ""; problemSettings = ""; notice = ""
        if let title { self.title = title }
        suggested = title ?? ""
        AVCaptureDevice.requestAccess(for: .audio) { micAllowed in
            SFSpeechRecognizer.requestAuthorization { speech in
                DispatchQueue.main.async { MainActor.assumeIsolated { self.begin(micAllowed, speech) } }
            }
        }
    }
    private func fail(_ message: String, settings: String = "") {
        problem = message; problemSettings = settings
        MeetingNotice.post("meeting.problem", T("Carry could not record", "Carry kayıt yapamadı"), message)
    }
    private func begin(_ micAllowed: Bool, _ speech: SFSpeechRecognizerAuthorizationStatus) {
        guard !recording else { return }
        guard micAllowed else {
            return fail(T("Carry may not use the microphone. Allow it in System Settings › Privacy & Security › Microphone.",
                          "Carry mikrofonu kullanamıyor. Sistem Ayarları › Gizlilik ve Güvenlik › Mikrofon bölümünden izin verin."),
                        settings: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")
        }
        guard speech == .authorized else {
            return fail(T("Carry may not transcribe speech. Allow it in System Settings › Privacy & Security › Speech Recognition.",
                          "Carry konuşmayı yazıya dökemiyor. Sistem Ayarları › Gizlilik ve Güvenlik › Konuşma Tanıma bölümünden izin verin."),
                        settings: "x-apple.systempreferences:com.apple.preference.security?Privacy_SpeechRecognition")
        }
        guard let me = SpeechStream(speaker: "me", locale: Self.locale) else {
            return fail(T("This Mac cannot transcribe this language on the device. Choose another meeting language.",
                          "Bu Mac bu dili cihaz üstünde yazıya dökemiyor. Başka bir toplantı dili seçin."))
        }
        var all = [me]
        var tap: AnyObject? = nil
        if #available(macOS 14.2, *), let others = SpeechStream(speaker: "others", locale: Self.locale) {
            let capture = SystemAudioCapture()
            capture.onBuffer = { others.append($0) }
            tap = capture; all.append(others)
        }
        started = Date()
        audio = keepAudio(all)
        for s in all {
            s.onUnavailable = { DispatchQueue.main.async { MainActor.assumeIsolated { MeetingRecorder.shared.dictationOff() } } }
            s.start(origin: started)
        }
        let mic = MicCapture()
        mic.onBuffer = { me.append($0) }
        mic.onLost = { MainActor.assumeIsolated { MeetingRecorder.shared.lost(T("The microphone stopped after the input device changed. Carry still records the call audio; choose a microphone in System Settings › Sound.", "Giriş aygıtı değişince mikrofon durdu. Carry görüşmenin sesini kaydetmeye devam ediyor; Sistem Ayarları › Ses bölümünden bir mikrofon seçin.")) } }
        do { try mic.start() } catch {
            for s in all { Task { await s.finish() } }
            dropAudio(all)
            return fail(T("The microphone could not start: \(error.localizedDescription)", "Mikrofon açılamadı: \(error.localizedDescription)"))
        }
        hearsSystem = false
        if #available(macOS 14.2, *), let capture = tap as? SystemAudioCapture {
            capture.onLost = { MainActor.assumeIsolated {
                MeetingRecorder.shared.hearsSystem = false
                MeetingRecorder.shared.lost(T("The call audio stopped after the output device changed; only the microphone is recorded now.", "Çıkış aygıtı değişince görüşmenin sesi kesildi; artık yalnız mikrofon kaydediliyor."))
            } }
            do { try capture.start(); hearsSystem = true } catch {
                let unheard = all.removeLast()  // the microphone alone still works
                unheard.track?.close(); unheard.track = nil
                if let audio { try? FileManager.default.removeItem(at: audio.appendingPathComponent("others.wav")) }
                Task { await unheard.finish() }
            }
        }
        self.mic = mic; system = hearsSystem ? tap : nil; streams = all
        elapsed = 0; lines = []; partials = []; journaled = -1; recording = true
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in MainActor.assumeIsolated { MeetingRecorder.shared.tick() } }
    }
    /// A folder for this meeting's audio in the workspace, one WAV a side; nil when there is no
    /// workspace or the files cannot be made (Apple's transcript still is).
    private func keepAudio(_ all: [SpeechStream]) -> URL? {
        guard !workspace.isEmpty else { return nil }
        let folder = URL(fileURLWithPath: workspace).appendingPathComponent("meet-audio").appendingPathComponent(UUID().uuidString)
        guard (try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)) != nil else { return nil }
        for s in all { s.track = AudioTrack(url: folder.appendingPathComponent("\(s.speaker).wav"), origin: started) }
        return folder
    }
    private func dropAudio(_ all: [SpeechStream]) {
        for s in all { s.track?.close(); s.track = nil }
        if let audio { try? FileManager.default.removeItem(at: audio) }
        audio = nil
    }
    /// Part of the recording stopped mid-meeting: say so, the rest goes on.
    private func lost(_ message: String) {
        guard recording else { return }
        problem = message; problemSettings = ""
        MeetingNotice.post("meeting.lost", T("Part of the recording stopped", "Kaydın bir kısmı durdu"), message)
    }
    /// Tells a running Whisper job to pause: a call has the microphone, or Carry records. The
    /// job reads the flag's age, so a quit app never leaves it paused.
    func markBusy(_ busy: Bool) {
        guard !workspace.isEmpty else { return }
        let flag = URL(fileURLWithPath: workspace).appendingPathComponent("meet-busy").path
        if busy { FileManager.default.createFile(atPath: flag, contents: nil) }
        else if FileManager.default.fileExists(atPath: flag) { try? FileManager.default.removeItem(atPath: flag) }
    }
    private func tick() {
        elapsed = Date().timeIntervalSince(started)
        lines = streams.flatMap { $0.utterances }.sorted { $0.start < $1.start }
        partials = streams.compactMap { s in s.partial.isEmpty ? nil : Utterance(start: elapsed, speaker: s.speaker, text: s.partial) }
        if Int(elapsed) % 10 == 0, lines.count != journaled, let audio {
            journal(saveRequest(lines, duration: elapsed, started: started, title: title, micOnly: !hearsSystem, audio: audio), in: audio)
            journaled = lines.count
        }
    }
    private func saveRequest(_ all: [Utterance], duration: Double, started: Date, title: String, micOnly: Bool, audio: URL?) -> [String: Any] {
        let iso = ISO8601DateFormatter(); iso.timeZone = .current
        // The note is in the language the meeting was transcribed in.
        // A title nobody typed (empty, or the app's guess from the call) is replaced by the meeting's subject.
        let auto = title.trimmingCharacters(in: .whitespaces).isEmpty || title == suggested
        var request: [String: Any] = ["action": "meeting_save", "title": title, "title_auto": auto, "started": iso.string(from: started), "duration": duration,
                                      "language": MeetingRecorder.locale.hasPrefix("tr") ? "Turkish" : "English", "mic_only": micOnly,
                                      "segments": all.map { ["start": $0.start, "speaker": $0.speaker, "text": $0.text] }]
        if let audio { request["audio"] = audio.path }
        return request
    }
    /// The transcript so far, next to the meeting's audio: a crash or a failed save loses nothing,
    /// and the next launch offers it again.
    private func journal(_ request: [String: Any], in folder: URL) {
        guard let data = try? JSONSerialization.data(withJSONObject: request) else { return }
        try? data.write(to: folder.appendingPathComponent(Self.journalName), options: .atomic)
    }
    private func dropJournal(_ request: [String: Any]) {
        guard let path = request["audio"] as? String else { return }
        try? FileManager.default.removeItem(atPath: URL(fileURLWithPath: path).appendingPathComponent(Self.journalName).path)
    }
    /// At launch: a meeting whose save never finished (Carry quit or crashed) waits to be saved again.
    func recover() {
        guard !workspace.isEmpty, unsaved == nil else { return }
        let root = URL(fileURLWithPath: workspace).appendingPathComponent("meet-audio")
        let folders = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        func modified(_ url: URL) -> Date { (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast }
        let journals = folders.map { $0.appendingPathComponent(Self.journalName) }.filter { FileManager.default.fileExists(atPath: $0.path) }
        guard let newest = journals.max(by: { modified($0) < modified($1) }), let data = try? Data(contentsOf: newest),
              let request = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              !((request["segments"] as? [Any]) ?? []).isEmpty else { return }
        unsaved = request
        problem = T("A meeting was not saved when Carry last closed. Its transcript is kept; save it again.",
                    "Carry son kapandığında bir toplantı kaydedilmemişti. Transkripti duruyor; yeniden kaydedin.")
    }
    /// Runs `done` once no save is under way.
    func whenSaved(_ done: @escaping () -> Void) {
        if saving { savedWaiters.append(done) } else { done() }
    }
    private func halt() {
        timer?.invalidate(); timer = nil
        mic?.stop(); mic = nil
        if #available(macOS 14.2, *) { (system as? SystemAudioCapture)?.stop() }
        system = nil
        recording = false
    }
    /// Siri and Dictation are off: macOS refuses every recognition, so nothing would be saved.
    func dictationOff() {
        guard recording else { return }
        halt(); dropAudio(streams); streams = []; lines = []; partials = []
        fail(T("Turn on Dictation to transcribe meetings: System Settings › Keyboard › Dictation. Carry uses the recognizer on this Mac; no audio leaves it.",
               "Toplantıları yazıya dökmek için Dikte'yi açın: Sistem Ayarları › Klavye › Dikte. Carry bu Mac'teki tanıyıcıyı kullanır; ses Mac'ten çıkmaz."),
             settings: "x-apple.systempreferences:com.apple.Keyboard-Settings.extension")
    }
    func stop(then done: (() -> Void)? = nil) {
        guard recording else { done?(); return }
        let duration = Date().timeIntervalSince(started), started = started, title = title, streams = streams
        let micOnly = !hearsSystem, audio = audio
        halt(); saving = true
        Task {
            for s in streams { await s.finish() }
            for s in streams { s.track?.close(); s.track = nil }
            let all = streams.flatMap { $0.utterances }.sorted { $0.start < $1.start }
            await MainActor.run {
                self.streams = []; self.lines = all; self.partials = []; self.audio = nil
                // The live recognizer can hear nothing of a side the audio holds: the audio still
                // goes to Whisper, which writes the transcript.
                guard !all.isEmpty || audio != nil else {
                    if let audio { try? FileManager.default.removeItem(at: audio) }
                    self.saving = false
                    self.notice = T("Nothing was heard, so nothing was saved.", "Hiçbir şey duyulmadı, bu yüzden bir şey kaydedilmedi.")
                    done?(); return
                }
                let request = self.saveRequest(all, duration: duration, started: started, title: title, micOnly: micOnly, audio: audio)
                if let audio { self.journal(request, in: audio) }
                self.save(request, then: done)
            }
        }
    }
    /// Sends the transcript to be saved; on failure it stays here so it can be sent again.
    func save(_ request: [String: Any], then done: (() -> Void)? = nil) {
        saving = true; unsaved = nil
        var request = request
        request["workspace"] = workspace
        let name = str(request, "title", "")
        AppDelegate.worker.call(request) { result in
            DispatchQueue.main.async { MainActor.assumeIsolated {
                self.saving = false
                switch result {
                case .success(let value):
                    self.dropJournal(request)
                    let path = str(value, "path", "")
                    self.title = ""; self.changed += 1
                    self.notice = T("Saved; the summary is on its way.", "Kaydedildi; özet hazırlanıyor.")
                    self.follow(path, str(value, "title", name))
                case .failure(let e) where (e as? UIError)?.message == "meeting_transcript_empty"
                                            && ((request["segments"] as? [Any]) ?? []).isEmpty:
                    self.dropJournal(request)  // no Whisper on this Mac, and the live recognizer heard nothing
                    self.notice = T("Nothing was heard, so nothing was saved.", "Hiçbir şey duyulmadı, bu yüzden bir şey kaydedilmedi.")
                case .failure(let e):
                    self.unsaved = request
                    self.problem = T("The transcript could not be saved: \(e.localizedDescription). It is kept until you save it again.",
                                     "Transkript kaydedilemedi: \(e.localizedDescription). Yeniden kaydedene kadar burada tutuluyor.")
                }
                done?()
                let waiters = self.savedWaiters; self.savedWaiters = []
                waiters.forEach { $0() }
            } }
        }
    }
    /// Watches a running summary and says when it is done, even with the window closed.
    func follow(_ path: String, _ title: String) {
        summaries[path] = title
        guard poll == nil else { return }
        poll = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { _ in MainActor.assumeIsolated { MeetingRecorder.shared.checkSummaries() } }
    }
    private func checkSummaries() {
        AppDelegate.worker.call(["action": "meeting_list", "workspace": workspace]) { result in
            DispatchQueue.main.async { MainActor.assumeIsolated {
                guard case .success(let value) = result else { return }
                for m in value["meetings"] as? [[String: Any]] ?? [] {
                    let path = str(m, "path", "")
                    guard let title = self.summaries[path], ["done", "failed", "raw"].contains(str(m, "status")) else { continue }
                    self.summaries[path] = nil; self.changed += 1
                    if str(m, "status") == "done" {
                        MeetingNotice.post("meeting.done." + path, T("Meeting summary ready", "Toplantı özeti hazır"),
                                           str(m, "digest", "") != "" ? T("\(title): its decisions and open items wait on the Review page.", "\(title): kararları ve açık işleri İncele sayfasında sizi bekliyor.")
                                                                       : T("\(title): summary written to the meeting note.", "\(title): özet toplantı notuna yazıldı."))
                    } else if str(m, "status") == "raw" {
                        MeetingNotice.post("meeting.raw." + path, T("Meeting transcript saved", "Toplantı transkripti kaydedildi"),
                                           T("\(title): no assistant is connected, so it was not summarised. Connect one under Settings › Assistants.",
                                             "\(title): bağlı asistan olmadığı için özetlenmedi. Ayarlar › Asistanlar bölümünden bağlayın."))
                    } else {
                        MeetingNotice.post("meeting.failed." + path, T("No meeting summary", "Toplantı özeti çıkmadı"),
                                           T("\(title): the transcript is saved. Retry the summary on the Meetings page.", "\(title): transkript kayıtlı. Özeti Toplantılar sayfasından yeniden deneyin."))
                    }
                }
                if self.summaries.isEmpty { self.poll?.invalidate(); self.poll = nil }
            } }
        }
    }
}

/// Asks when another app opens the microphone (a call is starting), and reminds when it
/// closes it while Carry still records. Carry's own recording is never counted.
@MainActor final class MeetingWatcher {
    static let shared = MeetingWatcher()
    private var timer: Timer?
    private var last: [String] = []
    private var heard = false, quiet = 0, reminded = false
    func start() {
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { _ in MainActor.assumeIsolated { MeetingWatcher.shared.check() } }
    }
    private func check() {
        let recorder = MeetingRecorder.shared
        let users = MicUsers.current().filter { $0 != Bundle.main.bundleIdentifier }
        defer { last = users }
        recorder.markBusy(!users.isEmpty || recorder.recording)
        guard meetingMenuBar else { return }
        if recorder.recording {
            if !users.isEmpty { heard = true; quiet = 0 } else if heard { quiet += 1 }
            if quiet == 3 && !reminded {
                reminded = true
                MeetingNotice.post("meeting.end", T("Did the meeting end?", "Toplantı bitti mi?"),
                                   T("No other app uses the microphone now. Carry is still recording.", "Mikrofonu artık başka bir uygulama kullanmıyor. Carry kayda devam ediyor."), category: "meeting.end")
            }
            return
        }
        heard = false; quiet = 0; reminded = false
        guard last.isEmpty, let first = users.first, !recorder.saving else { return }
        let app = MicUsers.appName(first)
        MeetingNotice.post("meeting.start", T("A meeting started. Record it?", "Toplantı başladı, kaydedilsin mi?"),
                           app.map { T("\($0) is using the microphone. Carry transcribes on this Mac; the audio never leaves it and is deleted once transcribed.", "\($0) mikrofonu kullanıyor. Carry bu Mac'te yazıya döker; ses Mac'ten çıkmaz, yazıya döküldükten sonra silinir.") }
                               ?? T("An app is using the microphone. Carry transcribes on this Mac; the audio never leaves it and is deleted once transcribed.", "Bir uygulama mikrofonu kullanıyor. Carry bu Mac'te yazıya döker; ses Mac'ten çıkmaz, yazıya döküldükten sonra silinir."),
                           category: "meeting.start")
        pendingTitle = app.map { T("\($0) meeting", "\($0) toplantısı") } ?? ""
    }
    /// The title a recording started from the notification gets.
    var pendingTitle = ""
}

struct MeetingsView: View {
    @ObservedObject var model: Model
    @ObservedObject var recorder = MeetingRecorder.shared
    @State private var meetings: [[String: Any]] = []
    @State private var source = ""  // the notes folder meetings are saved to
    @AppStorage("meetingMenuBar") private var menuBar = true
    @AppStorage("meetingLocale") private var locale = Lang.code == "tr" ? "tr-TR" : "en-US"
    @AppStorage("whisperAsked") private var whisperAsked = false  // the download is offered once
    @State private var whisper: [String: Any] = [:]
    private let poll = Timer.publish(every: 4, on: .main, in: .common).autoconnect()
    var running: Bool { meetings.contains { ["pending", "transcribing", "running"].contains(str($0, "status")) } || downloading }
    var downloading: Bool { str(whisper["download"] as? [String: Any] ?? [:], "state") == "running" }
    var body: some View {
        HSplitView {
            VStack(alignment: .leading, spacing: 12) {
                Text(pageName("Meetings")).font(.title.bold())
                Text(T("Record a meeting on this Mac. Carry writes down what is said and, when it ends, your connected assistant summarises it; the audio is not kept.",
                       "Toplantıyı bu Mac'te kaydedin. Carry konuşulanı yazıya döker, bitince bağlı asistanınız özetler; ses saklanmaz."))
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                whisperBox
                if !recorder.problem.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(recorder.problem).fixedSize(horizontal: false, vertical: true)
                        HStack {
                            if !recorder.problemSettings.isEmpty, let url = URL(string: recorder.problemSettings) {
                                Button(T("Open System Settings", "Sistem Ayarları'nı aç")) { NSWorkspace.shared.open(url) }
                            }
                            if let unsaved = recorder.unsaved { Button(T("Save again", "Yeniden kaydet")) { recorder.problem = ""; recorder.save(unsaved) } }
                            Spacer()
                            Button { recorder.problem = "" } label: { Image(systemName: "xmark") }.buttonStyle(.plain)
                        }
                    }.padding(10).foregroundStyle(.red).background(Color.red.opacity(0.07)).clipShape(RoundedRectangle(cornerRadius: 8))
                }
                if !recorder.notice.isEmpty && !recorder.recording {
                    Text(recorder.notice).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                recorderBox
                Divider()
                if meetings.isEmpty {
                    Text(T("No meetings yet.", "Henüz toplantı yok.")).foregroundStyle(.secondary)
                    Spacer()
                } else {
                    List {
                        ForEach(meetings.map { str($0, "path") }, id: \.self) { path in
                            row(meetings.first { str($0, "path") == path } ?? [:])
                                .listRowBackground(str(model.note, "path", "") == path ? Color.accentColor.opacity(0.15) : Color.clear)
                        }
                    }.listStyle(.inset)
                }
                Toggle(T("Stay in the menu bar and ask when a meeting starts", "Menü çubuğunda kal, toplantı başlayınca sor"), isOn: $menuBar).font(.callout)
            }.padding(18).frame(minWidth: 320, idealWidth: 380, maxWidth: 480)
            if recorder.recording || recorder.saving { LiveTranscript(recorder: recorder).frame(minWidth: 380, maxWidth: .infinity) }
            else { NoteView(model: model, meetings: true).frame(minWidth: 380, idealWidth: 480, maxWidth: .infinity) }
        }
        .onAppear(perform: load)
        .onChange(of: recorder.changed) { load() }
        .onReceive(poll) { _ in if running { load() } }
    }
    @ViewBuilder var recorderBox: some View {
        VStack(alignment: .leading, spacing: 10) {
            if recorder.recording {
                HStack(spacing: 8) {
                    Image(systemName: "record.circle.fill").foregroundStyle(.red)
                    Text(clock(recorder.elapsed)).font(.title2.monospacedDigit().weight(.semibold))
                    Spacer()
                    Badge(text: recorder.hearsSystem ? T("Microphone + call audio", "Mikrofon + görüşme sesi") : T("Microphone only", "Yalnız mikrofon"))
                }
                TextField(T("Title, e.g. Weekly planning", "Başlık, örn. Haftalık planlama"), text: $recorder.title).textFieldStyle(.roundedBorder)
                Button { recorder.stop() } label: { Label(T("Stop and save", "Durdur ve kaydet"), systemImage: "stop.fill").frame(maxWidth: .infinity) }
                    .buttonStyle(.borderedProminent).tint(.red).controlSize(.large)
            } else if recorder.saving {
                HStack { ProgressView().controlSize(.small); Text(T("Saving the transcript…", "Transkript kaydediliyor…")) }
            } else {
                TextField(T("Title (optional)", "Başlık (isteğe bağlı)"), text: $recorder.title).textFieldStyle(.roundedBorder)
                HStack {
                    Button { recorder.start() } label: { Label(T("Start recording", "Kaydı başlat"), systemImage: "record.circle") }
                        .buttonStyle(.borderedProminent).controlSize(.large)
                    Spacer()
                    Picker(T("Language", "Dil"), selection: $locale) { Text("Türkçe").tag("tr-TR"); Text("English").tag("en-US") }.frame(width: 170)
                }
                if #unavailable(macOS 14.2) {
                    Text(T("On this macOS only your microphone is recorded; macOS 14.2 or later also hears the call.", "Bu macOS'ta yalnız mikrofonunuz kaydedilir; macOS 14.2 ve sonrası görüşmenin sesini de duyar."))
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
        }.padding(12).background(Color.secondary.opacity(0.06)).clipShape(RoundedRectangle(cornerRadius: 10))
    }
    /// The Whisper model is offered once (874 MB); without it Apple's live transcript stays.
    @ViewBuilder var whisperBox: some View {
        let job = whisper["download"] as? [String: Any] ?? [:]
        if whisper["installed"] as? Bool == true {
            Label(T("Whisper is ready", "Whisper hazır"), systemImage: "checkmark.seal.fill").font(.callout).foregroundStyle(.green)
                .help(T("Each meeting is transcribed again on this Mac once it ends, then the audio is deleted.", "Her toplantı bitince bu Mac'te yeniden yazıya dökülür, sonra ses silinir."))
        } else if whisper["runtime"] as? Bool == true, !whisperAsked || downloading {
            VStack(alignment: .leading, spacing: 8) {
                Text(T("More accurate transcripts", "Daha doğru transkript")).fontWeight(.medium)
                Text(T("Whisper transcribes each meeting again on this Mac once it ends, more accurately than the live transcript. It needs a one-time download of \(megabytes(whisper["bytes"])) MB; the audio never leaves this Mac and is deleted once transcribed.",
                       "Whisper her toplantıyı bitince bu Mac'te yeniden, canlı transkriptten daha doğru yazıya döker. Bir kez \(megabytes(whisper["bytes"])) MB indirmesi gerekir; ses Mac'ten çıkmaz, yazıya döküldükten sonra silinir."))
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                if downloading {
                    ProgressView(value: Double(megabytes(job["completed"])), total: Double(max(megabytes(job["total"]), 1)))
                    Text(T("Downloading… \(megabytes(job["completed"])) of \(megabytes(job["total"])) MB", "İndiriliyor… \(megabytes(job["total"])) MB'ın \(megabytes(job["completed"])) MB'ı")).font(.caption).foregroundStyle(.secondary)
                } else {
                    if ["failed", "interrupted"].contains(str(job, "state")) {
                        Text(T("The download did not finish. Try again.", "İndirme tamamlanmadı. Yeniden deneyin.")).font(.caption).foregroundStyle(.red)
                    }
                    HStack {
                        Button(T("Download", "İndir")) { model.run("whisper_download") { _ in load() } }.buttonStyle(.borderedProminent)
                        Button(T("Not now", "Şimdi değil")) { whisperAsked = true }
                    }
                }
            }.padding(12).background(Color.accentColor.opacity(0.07)).clipShape(RoundedRectangle(cornerRadius: 10))
        }
    }
    func megabytes(_ value: Any?) -> Int { Int(((value as? NSNumber)?.doubleValue ?? 0) / 1_000_000) }
    @ViewBuilder func row(_ m: [String: Any]) -> some View {
        let status = str(m, "status")
        VStack(alignment: .leading, spacing: 4) {
            Button { model.openNote(str(m, "path"), source: source) } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Text(str(m, "title")).fontWeight(.medium).lineLimit(2)
                    Text(dayLabel(String(str(m, "started").prefix(10))) + " " + String(str(m, "started").dropFirst(11).prefix(5)) + " · " + T("\(str(m, "minutes")) min", "\(str(m, "minutes")) dk"))
                        .font(.caption).foregroundStyle(.secondary)
                }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
            }.buttonStyle(.plain)
            HStack(spacing: 8) {
                switch status {
                case "done":
                    Badge(text: T("Summary ready", "Özet hazır"), color: .green)
                case "failed":
                    Badge(text: T("No summary", "Özet çıkmadı"), color: .red)
                    Button(T("Retry", "Yeniden dene")) { model.run("meeting_summarize", ["path": str(m, "path")]) { _ in load() } }.buttonStyle(.link).font(.caption)
                case "raw":
                    Badge(text: T("Transcript only", "Yalnız transkript"), color: .orange)
                    Button(T("Summarise", "Özetle")) { model.run("meeting_summarize", ["path": str(m, "path")]) { _ in load() } }.buttonStyle(.link).font(.caption)
                case "transcribing":
                    ProgressView().controlSize(.mini)
                    Text(T("Transcribing on this Mac…", "Bu Mac'te yazıya dökülüyor…")).font(.caption).foregroundStyle(.secondary)
                default:
                    ProgressView().controlSize(.mini)
                    Text(T("Summarising…", "Özetleniyor…")).font(.caption).foregroundStyle(.secondary)
                }
            }
            if status == "failed", str(m, "error", "") != "" { Text(meetingError(str(m, "error"))).font(.caption2).foregroundStyle(.secondary).lineLimit(3) }
        }.padding(.vertical, 3)
    }
    func load() {
        model.run("meeting_list", clearError: false, quiet: true) { value in
            meetings = value["meetings"] as? [[String: Any]] ?? []; source = str(value, "source_id", "")
        }
        model.run("whisper_status", clearError: false, quiet: true) { whisper = $0 }
    }
}

/// Why a summary did not come out, in words the owner can act on.
func meetingError(_ error: String) -> String {
    let nobody = T("No assistant is connected to summarise it: connect Claude Code or Codex under Settings › Assistants, then retry.",
                   "Özetleyecek bağlı bir asistan yok: Ayarlar › Asistanlar bölümünden Claude Code ya da Codex'i bağlayın, sonra yeniden deneyin.")
    if ["no_extraction_client", "no_connected_assistant"].contains(error) { return nobody }
    guard error.hasPrefix("assistant_failed") else {
        return error == "extraction_unparseable" ? T("Your assistant's answer could not be read. Retry.", "Asistanınızın cevabı okunamadı. Yeniden deneyin.") : error
    }
    let said = error.dropFirst("assistant_failed".count).trimmingCharacters(in: CharacterSet(charactersIn: ": "))
    // Apple's on-device model (used only when chosen by hand) is off: the owner's assistant is the way out.
    let appleOff = said.contains("apple_model_unavailable") ? T(" Apple's model on this Mac is not available either (Apple Intelligence).",
                                                                 " Apple'ın bu Mac'teki modeli de kullanılamıyor (Apple Intelligence).") : ""
    if ["authenticate", "login", "logged in", "sign in"].contains(where: { said.lowercased().contains($0) }) {
        return T("Your assistant is signed out. Open it in Terminal (claude or codex), sign in, then retry.",
                 "Asistanınızın oturumu kapanmış. Terminal'de açıp (claude ya da codex) yeniden giriş yapın, sonra yeniden deneyin.") + appleOff
    }
    if !appleOff.isEmpty && !said.contains("|") { return nobody }
    return T("Your assistant could not answer: \(said)", "Asistanınız cevap veremedi: \(said)")
}

/// What has been said so far, newest at the bottom; the line being heard is shown faded.
struct LiveTranscript: View {
    @ObservedObject var recorder: MeetingRecorder
    func who(_ speaker: String) -> String { speaker == "me" ? T("Me", "Ben") : T("Others", "Karşı taraf") }
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(T("Live transcript", "Canlı transkript")).font(.headline).padding(16)
            Divider()
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        ForEach(Array(recorder.lines.enumerated()), id: \.offset) { _, u in line(u, faded: false) }
                        ForEach(Array(recorder.partials.enumerated()), id: \.offset) { _, u in line(u, faded: true) }
                        Color.clear.frame(height: 1).id("end")
                    }.padding(16)
                }
                .onChange(of: recorder.lines.count + recorder.partials.map(\.text.count).reduce(0, +)) { proxy.scrollTo("end", anchor: .bottom) }
            }
            if recorder.lines.isEmpty && recorder.partials.isEmpty {
                Text(T("Listening… Words appear here a moment after they are said.", "Dinleniyor… Söylenenler birkaç saniye içinde burada görünür."))
                    .foregroundStyle(.secondary).padding(16)
            }
        }
    }
    func line(_ u: Utterance, faded: Bool) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(clock(u.start)).font(.caption.monospacedDigit()).foregroundStyle(.secondary).frame(width: 46, alignment: .leading)
            Text(who(u.speaker)).font(.caption.weight(.semibold)).foregroundStyle(u.speaker == "me" ? Color.accentColor : .orange).frame(width: 80, alignment: .leading)
            Text(u.text).foregroundStyle(faded ? .secondary : .primary).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
        }
    }
}

/// The menu bar item: record or stop a meeting, open Carry.
struct MeetingMenu: View {
    @ObservedObject var recorder = MeetingRecorder.shared
    var body: some View {
        if recorder.recording {
            Text(T("Recording · ", "Kaydediliyor · ") + clock(recorder.elapsed))
            Button(T("Stop and save", "Durdur ve kaydet")) { recorder.stop() }
        } else if recorder.saving {
            Text(T("Saving the transcript…", "Transkript kaydediliyor…"))
        } else {
            Button(T("Record a meeting", "Toplantı kaydet")) { recorder.start() }
        }
        Divider()
        Button(T("Open Carry", "Carry'yi aç")) { MainWindow.show() }
        Button(T("Meetings", "Toplantılar")) { MainWindow.show(); recorder.openMeetings += 1 }
        Divider()
        Button(T("Quit Carry", "Carry'den çık")) { NSApp.terminate(nil) }
    }
}

/// The Carry logo for the menu bar: the rounded square with its C cut out, as a template
/// image so macOS tints it for a light or dark menu bar.
let menuBarLogo: NSImage = {
    let image = NSImage(size: NSSize(width: 18, height: 18), flipped: false) { rect in
        NSBezierPath(roundedRect: rect.insetBy(dx: 1, dy: 1), xRadius: 3.6, yRadius: 3.6).fill()
        guard let ctx = NSGraphicsContext.current?.cgContext else { return true }
        ctx.setBlendMode(.clear)
        ctx.setLineWidth(2.5); ctx.setLineCap(.round)
        let open = CGFloat.pi / 4.2  // the icon's own opening
        ctx.addArc(center: CGPoint(x: 9, y: 9), radius: 4.4, startAngle: open, endAngle: -open, clockwise: false)
        ctx.strokePath()
        return true
    }
    image.isTemplate = true
    return image
}()

/// The logo, and the elapsed time while a meeting is being recorded.
struct MeetingMenuLabel: View {
    @ObservedObject var recorder = MeetingRecorder.shared
    @Environment(\.openWindow) private var openWindow
    var body: some View {
        HStack(spacing: 4) {
            Image(nsImage: menuBarLogo).accessibilityLabel("Carry")
            if recorder.recording { Text(clock(recorder.elapsed)).monospacedDigit() }
        }
        .onAppear { MainWindow.open = openWindow }
    }
}

// MARK: - Sign-in and profile

/// Sign-in: the company mail and the name the team notes use, then Trello. There is no password:
/// it only tells Carry whose cards and notes to show. The token goes to the core, never to a log.
struct LoginSheet: View {
    @ObservedObject var model: Model
    @Environment(\.dismiss) private var dismiss
    @State private var email = ""
    @State private var name = ""
    @State private var guessed = ""
    @State private var typed = false
    @State private var error = ""
    @State private var working = false
    @State private var pending: Task<Void, Never>?
    static let other = "\u{0}other"
    var names: [String] { model.profile["names"] as? [String] ?? [] }
    var domains: [String] { model.profile["email_domains"] as? [String] ?? [] }
    var picked: Binding<String> {
        Binding(get: { typed ? Self.other : name },
                set: { value in if value == Self.other { typed = true; name = "" } else { typed = false; name = value } })
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if model.loginStep == 0 { mailStep } else { trelloStep }
            if !error.isEmpty { Text(error).foregroundStyle(.red).font(.callout).fixedSize(horizontal: false, vertical: true) }
        }
        .padding(28).frame(width: 500)
        .onAppear {
            email = str(model.me, "email", ""); name = str(model.me, "name", "")
            typed = !name.isEmpty && !names.contains(name)
            if model.profile.isEmpty { model.loadProfile() }
        }
    }
    @ViewBuilder var mailStep: some View {
        Label(T("Sign in to Carry", "Carry'ye giriş"), systemImage: "person.crop.circle").font(.title2.bold())
        Text(T("Your company mail tells Carry whose Trello cards and team notes to show on Home. There is no password; the mail stays on this Mac.",
               "Şirket mailiniz, Carry'nin ana sayfada hangi Trello kartlarını ve ekip notlarını göstereceğini belirler. Şifre yok; mail yalnız bu Mac'te durur."))
            .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        TextField(T("Company mail", "Şirket mailiniz"), text: $email).textFieldStyle(.roundedBorder).textContentType(.emailAddress)
            .onChange(of: email) {
                // Asked once typing pauses, not at every key: each answer reads the team's names.
                pending?.cancel()
                pending = Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 400_000_000)
                    if !Task.isCancelled { suggest() }
                }
            }
        if !domains.isEmpty {
            Text(T("Ends with ", "Şununla bitmeli: ") + domains.map { "@" + $0 }.joined(separator: T(" or ", " ya da "))).font(.caption).foregroundStyle(.secondary)
        }
        Picker(T("Your name in the team notes", "Ekip notlarındaki adınız"), selection: picked) {
            Text(T("Choose", "Seç")).tag("")
            ForEach(names, id: \.self) { Text($0).tag($0) }
            Text(T("Not in the list", "Listede yok")).tag(Self.other)
        }
        if typed { TextField(T("Your name", "Adınız"), text: $name).textFieldStyle(.roundedBorder) }
        Text(T("The name in the owner field of the team notes: notes waiting for your review then show up among your work.",
               "Ekip notlarının sahip alanında geçen adınız: incelemenizi bekleyen notlar böylece işlerinizin arasında görünür."))
            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        HStack {
            Button(model.signedIn ? T("Cancel", "Vazgeç") : T("Later", "Sonra")) { dismiss() }
            Spacer()
            if working { ProgressView().controlSize(.small) }
            Button(T("Continue", "Devam")) { save() }.buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                .disabled(email.trimmingCharacters(in: .whitespaces).isEmpty || name.trimmingCharacters(in: .whitespaces).isEmpty || working)
        }.padding(.top, 6)
    }
    @ViewBuilder var trelloStep: some View {
        Label(T("Connect Trello", "Trello'yu bağla"), systemImage: "square.stack").font(.title2.bold())
        Text(T("Home then shows the open cards assigned to you. Carry asks Trello only for permission to read: it never changes a card.",
               "Böylece ana sayfa size atanmış açık kartları gösterir. Carry Trello'dan yalnız okuma izni ister: hiçbir kartı değiştirmez."))
            .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        TrelloConnect(model: model)
        HStack {
            Spacer()
            Button(model.trelloConnected ? T("Done", "Tamam") : T("Skip for now", "Şimdilik atla")) { dismiss() }
        }.padding(.top, 6)
    }
    /// The name a mail suggests, unless one was already chosen by hand.
    func suggest() {
        guard email.contains("@"), name.isEmpty || name == guessed else { return }
        model.run("profile", ["email": email], clearError: false, quiet: true) { value in
            let guess = str(value, "guess", "")
            guard !guess.isEmpty, name.isEmpty || name == guessed else { return }
            guessed = guess; name = guess; typed = false
        }
    }
    func save() {
        error = ""; working = true
        model.request("profile_save", ["email": email, "name": name], clearError: false, quiet: true, orElse: { e in
            working = false; error = e.localizedDescription
        }) { value in
            working = false; model.profileChanged(value)
            // Trello follows only when the team notes hold the team's key; without it there would be nothing to click.
            if value["trello_connected"] as? Bool == true || value["trello_key_known"] as? Bool != true { dismiss() } else { model.loginStep = 1 }
        }
    }
}

/// Bottom left of the sidebar: who is signed in; a click opens the profile menu.
struct ProfileButton: View {
    @ObservedObject var model: Model
    @State private var open = false
    @State private var confirmLogout = false
    var initials: String {
        str(model.me, "name", "").split(separator: " ").prefix(2).compactMap { $0.first.map { String($0).uppercased(with: Locale(identifier: "tr")) } }.joined()
    }
    var body: some View {
        Button { open = true } label: {
            HStack(spacing: 10) {
                ZStack {
                    Circle().fill(model.signedIn ? Color.accentColor : Color.secondary.opacity(0.25))
                    if model.signedIn { Text(initials).font(.caption.bold()).foregroundStyle(.white) }
                    else { Image(systemName: model.teamConnected ? "person.fill" : "gearshape").foregroundStyle(.secondary) }
                }.frame(width: 30, height: 30)
                VStack(alignment: .leading, spacing: 1) {
                    Text(model.signedIn ? str(model.me, "name") : model.teamConnected ? T("Sign in", "Giriş yap") : T("Settings and help", "Ayarlar ve yardım"))
                        .fontWeight(.medium).lineLimit(1)
                    if model.signedIn || model.teamConnected {
                        Text(model.signedIn ? str(model.me, "email") : T("See your own work", "Kendi işlerinizi görün")).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                    }
                }
                Spacer(minLength: 0)
            }.contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .popover(isPresented: $open, arrowEdge: .trailing) { menu }
        .confirmationDialog(T("Sign out of Carry on this Mac?", "Bu Mac'te Carry'den çıkış yapılsın mı?"), isPresented: $confirmLogout) {
            Button(T("Sign out", "Çıkış yap"), role: .destructive) { model.run("profile_logout") { model.profileChanged($0) } }
        } message: {
            Text(T("Your profile and Trello connection are removed from this Mac. Your notes, index and settings stay.",
                   "Profiliniz ve Trello bağlantınız bu Mac'ten silinir. Notlarınız, indeksiniz ve ayarlarınız kalır."))
        }
    }
    func item(_ title: String, _ icon: String, role: ButtonRole? = nil, action: @escaping () -> Void) -> some View {
        Button(role: role) { open = false; action() } label: { Label(title, systemImage: icon).frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle()) }
            .buttonStyle(.plain).padding(.vertical, 3)
    }
    var menu: some View {
        VStack(alignment: .leading, spacing: 8) {
            if model.signedIn {
                VStack(alignment: .leading, spacing: 2) {
                    Text(str(model.me, "name")).font(.headline)
                    Text(str(model.me, "email")).font(.callout).foregroundStyle(.secondary)
                }
                Divider()
                Label(model.trelloConnected ? T("Trello connected", "Trello bağlı") : T("Trello not connected", "Trello bağlı değil"),
                      systemImage: model.trelloConnected ? "checkmark.circle.fill" : "circle").foregroundStyle(model.trelloConnected ? .green : .secondary)
                if model.trelloConnected {
                    item(T("Disconnect Trello", "Trello bağlantısını kes"), "xmark.circle") { model.run("trello_disconnect") { model.profileChanged($0) } }
                } else {
                    item(T("Connect Trello", "Trello'yu bağla"), "link") { model.signIn(step: 1) }
                }
                Divider()
                item(T("Edit profile", "Profili düzenle"), "pencil") { model.signIn() }
                item(T("Settings", "Ayarlar"), "gearshape") { model.page = "Settings" }
                item(T("How Carry works", "Carry nasıl çalışır?"), "questionmark.circle") { model.showGuide = true }
                Divider()
                item(T("Sign out", "Çıkış yap"), "rectangle.portrait.and.arrow.right", role: .destructive) { confirmLogout = true }
            } else {
                if model.teamConnected {
                    Text(T("Sign in with your company mail: Home then shows your Trello cards and the team notes waiting for you.",
                           "Şirket mailinizle giriş yapın: ana sayfa böylece Trello kartlarınızı ve sizi bekleyen ekip notlarını gösterir."))
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    item(T("Sign in", "Giriş yap"), "person.crop.circle") { model.signIn() }
                }
                item(T("Settings", "Ayarlar"), "gearshape") { model.page = "Settings" }
                item(T("How Carry works", "Carry nasıl çalışır?"), "questionmark.circle") { model.showGuide = true }
            }
        }.padding(16).frame(width: 280)
    }
}

extension Notification.Name {
    /// The app menu's Settings… (⌘,): Settings is a page of the main window, opened from the profile menu.
    static let openSettings = Notification.Name("carry.openSettings")
}

struct ContentView: View {
    @StateObject private var model = Model()
    private let ticks = Timer.publish(every: 2, on: .main, in: .common).autoconnect()
    @Environment(\.openWindow) private var openWindow
    let pages = [("Tasks", "rectangle.split.2x1"), ("Overview", "calendar"), ("Projects", "square.stack.3d.up"), ("Review", "checkmark.circle"), ("Meetings", "waveform"), ("Vault", "books.vertical"), ("Graph", "circle.hexagongrid"), ("Search", "magnifyingglass")]
    var body: some View {
        Group { if model.onboarding { Onboarding(model: model) } else {
        NavigationSplitView {
            VStack(alignment: .leading) {
                HStack(spacing: 10) {
                    Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 34, height: 34)
                    Text(L("Carry")).font(.system(size:26,weight:.semibold,design:.serif))
                }.padding(20)
                ScrollView {
                    VStack(alignment:.leading, spacing:4) {
                        ForEach(pages, id: \.0) { item in
                            if item.0 == "Meetings" {
                                Divider().padding(.vertical,12)
                                Text(T("LIBRARY","KÜTÜPHANE")).font(.system(size:10,weight:.semibold)).kerning(1).foregroundStyle(.secondary).padding(.horizontal,11).padding(.bottom,4)
                            }
                            let selected = model.page == item.0
                            let count = item.0 == "Review" ? model.reviewFiles.count + model.pendingReview : item.0 == "Tasks" ? model.waitingThreads : 0
                            Button { model.page = item.0 } label: {
                                HStack(spacing: 9) {
                                    Image(systemName:item.1).frame(width:19)
                                    Text(pageName(item.0)).fontWeight(selected ? .semibold : .regular)
                                    Spacer(minLength:0)
                                    if count > 0 { Text(String(count)).font(.caption.monospacedDigit()).padding(.horizontal,5).background(Color.secondary.opacity(0.12),in:Capsule()) }
                                }.padding(.horizontal,11).padding(.vertical,9)
                                .foregroundStyle(selected ? Desk.green : Color.primary)
                                .background(selected ? Desk.selected : .clear,in:RoundedRectangle(cornerRadius:9)).contentShape(Rectangle())
                            }.buttonStyle(.plain).accessibilityAddTraits(selected ? .isSelected : [])
                        }
                    }.padding(.horizontal,12)
                }
                ProfileButton(model: model).padding(.horizontal, 14).padding(.top, 8)
                VStack(alignment: .leading, spacing: 2) {
                    Text(T("PILOT · LOCAL", "PİLOT · YEREL")).fontWeight(.semibold)
                    if let version = versionLabel { Text(version) }
                }.font(.caption2).foregroundStyle(.secondary).padding(.horizontal, 20).padding(.bottom, 20).padding(.top, 4)
            }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading).background(Desk.paper).navigationSplitViewColumnWidth(min: 175, ideal: 190, max: 245)
        } detail: {
            VStack(spacing: 0) {
                if !model.error.isEmpty { banner(model.error, color: .red) }
                if !model.notice.isEmpty { banner(model.notice, color: .secondary) }
                if ["failed", "interrupted"].contains(str(model.job, "state")) {
                    banner(UIError(str(model.job, "error", L("The background task was interrupted. Retry from Settings."))).localizedDescription, color: .red)
                }
                Group {
                    switch model.page {
                    case "Vault": VaultView(model: model)
                    case "Projects": ProjectsView(model: model)
                    case "Tasks": TasksView(model: model)
                    case "Graph": GraphView(model: model)
                    case "Search": Search(model: model).disabled(model.busy)
                    case "Review": ReviewView(model: model).onAppear { model.leaveReadOnlyVault() }
                    case "Meetings": MeetingsView(model: model)
                    case "Proposals": Activity(model: model).disabled(model.busy)
                    case "Settings": SettingsView(model: model).disabled(model.busy)
                    default: Overview(model: model)
                    }
                }
                // An explicit ideal width: pages must shrink to the window, not ask for their
                // one-line text width (which pushed the sidebar off-screen).
                .frame(minWidth: 560, idealWidth: 780, maxWidth: .infinity, maxHeight: .infinity)
                Divider()
                // A running job shows here, not above the page: the bar keeps one height, so the page never moves.
                HStack {
                    if model.busy { ProgressView().controlSize(.small); Text(L("Working locally…")) }
                    else if model.jobShown { ProgressView().controlSize(.small); Text(model.jobText) }
                    else { Image(systemName: "internaldrive"); Text(model.workspace.isEmpty ? L("No workspace selected") : model.workspace).lineLimit(1).truncationMode(.middle).textSelection(.enabled) }
                    Spacer()
                    if !model.vault.isEmpty { Text(str(model.vault, "root")).lineLimit(1).truncationMode(.head) }
                }.frame(height: 16).font(.caption).foregroundStyle(.secondary).padding(10)
            }.tint(Desk.green).navigationTitle(pageName(model.page)).toolbar {
                Button(L("Refresh"), systemImage: "arrow.clockwise") { model.refresh() }.disabled(model.busy || model.workspace.isEmpty)
            }
        } } }.environment(\.locale, Lang.locale).frame(minWidth: 1020, minHeight: 680)
        .sheet(isPresented: $model.showGuide) { GuideSheet(model: model) }
        .sheet(isPresented: $model.showNewNote) { NewNoteSheet(model: model) }
        .sheet(isPresented: $model.showLogin) { LoginSheet(model: model) }.onReceive(ticks) { _ in model.tick() }.onAppear {
            if ProcessInfo.processInfo.environment["CARRY_MEASURE_STARTUP"] == "1" { print("carry_ui_ready"); fflush(stdout) }
            MainWindow.open = openWindow
            model.refresh()
        }
        .onReceive(MeetingRecorder.shared.$openMeetings.dropFirst()) { _ in model.page = "Meetings" }
        .onReceive(NotificationCenter.default.publisher(for: .openSettings)) { _ in model.page = "Settings" }
    }
    func banner(_ text: String, color: Color) -> some View {
        HStack(alignment: .top) {
            Text(text).font(.callout).textSelection(.enabled); Spacer()
            // A Review decision can be taken back while its notice is up.
            if !model.undoable.isEmpty && str(model.undoable, "notice") == text {
                // No ⌘Z: in the Fix field it undoes typing, and must never undo a decision.
                Button(T("Undo", "Geri al")) { model.undoDecision() }.controlSize(.small)
            }
            Button { model.error = ""; model.notice = ""; model.undoable = [:] } label: { Image(systemName: "xmark") }.buttonStyle(.plain)
        }.padding(12).foregroundStyle(color).background(color.opacity(0.07))
    }
}

#if !CARRY_VIEW_TESTS
@main struct CarryApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    var body: some Scene {
        WindowGroup("Carry", id: "main") { ContentView().disclosureGroupStyle(WholeRowDisclosure()) }.defaultSize(width: 1240, height: 820).commands {
            CommandGroup(replacing: .appSettings) {
                Button(T("Settings…", "Ayarlar…")) { NotificationCenter.default.post(name: .openSettings, object: nil) }.keyboardShortcut(",")
            }
        }
        MenuBarExtra(isInserted: $menuBar) { MeetingMenu() } label: { MeetingMenuLabel() }
    }
    @AppStorage("meetingMenuBar") private var menuBar = true
}
#endif

// MARK: - Turkish

let TR: [String: String] = [
    "Core stopped. Refresh to reconnect; check the result before repeating a write.": "Carry'nin arka plan hizmeti durdu. Yeniden bağlanmak için Yenile'ye basın; bir şey kaydediyorsanız tekrar denemeden önce kontrol edin.",
    "Core response exceeded the app limit.": "Çekirdeğin yanıtı uygulama sınırını aştı.",
    "Invalid core response.": "Çekirdekten geçersiz yanıt geldi.",
    "This build is missing GitHub support. Use the complete Carry pilot package.": "Bu sürümde GitHub desteği yok. Tam Carry pilot paketini kullanın.",
    "GitHub could not read this repository. Sign in and check that your account has access.": "GitHub bu repoyu okuyamadı. Giriş yapın ve hesabınızın erişimi olduğunu kontrol edin.",
    "GitHub could not be reached. Check your connection and retry.": "GitHub'a ulaşılamadı. Bağlantınızı kontrol edip tekrar deneyin.",
    "Enter a GitHub repository URL or owner/repository.": "Bir GitHub repo adresi ya da sahip/repo girin.",
    "No Markdown files were found in that folder. Check the repository, branch and folder.": "O klasörde Markdown dosyası bulunamadı. Repoyu, dalı ve klasörü kontrol edin.",
    "The model download did not finish. Check your connection and try again.": "Model indirmesi tamamlanmadı. Bağlantınızı kontrol edip tekrar deneyin.",
    "The relevance model could not be installed. Try again; the embedding model may already be ready.": "Alaka değerlendirme modeli kurulamadı. Tekrar deneyin; embedding modeli zaten hazır olabilir.",
    "This build is missing its model runtime. Use the complete Carry pilot package or install Ollama.": "Bu sürümde model çalışma ortamı yok. Tam Carry pilot paketini kullanın ya da Ollama kurun.",
    "The local model service could not start. Open Ollama and retry.": "Yerel model servisi başlatılamadı. Ollama'yı açıp tekrar deneyin.",
    "This folder has no Carry workspace. Create one or open an existing workspace folder.": "Bu klasörde Carry çalışma alanı yok. Yeni bir tane oluşturun ya da mevcut bir çalışma alanı klasörü açın.",
    "This folder already has a workspace. Use Open workspace.": "Bu klasörde zaten bir çalışma alanı var. “Çalışma alanını aç” seçeneğini kullanın.",
    "That source ID is already in use. Choose a different ID.": "Bu kaynak kimliği zaten kullanılıyor. Başka bir kimlik seçin.",
    "Use lowercase letters, numbers, hyphens or underscores for the source ID.": "Kaynak kimliğinde küçük harf, rakam, tire ya da alt çizgi kullanın.",
    "This folder overlaps an existing source. Choose a separate folder.": "Bu klasör mevcut bir kaynakla çakışıyor. Ayrı bir klasör seçin.",
    "Keep Carry’s workspace folder at <notes folder>/.carry/state or outside your Markdown source folders.": "Carry'nin çalışma alanı klasörünü <not klasörü>/.carry/state içinde ya da Markdown kaynak klasörlerinizin dışında tutun.",
    "Settings changed after the preview. Refresh and review a new preview. If setup was interrupted, use its rollback entry.": "Önizlemeden sonra ayarlar değişti. Yenileyip yeni önizlemeyi inceleyin. Kurulum yarıda kaldıysa geri alma kaydını kullanın.",
    "Settings changed after setup. Rollback stopped to preserve those edits. Review the changed files before disconnecting.": "Kurulumdan sonra ayarlar değişti. O düzenlemeleri korumak için geri alma durduruldu. Bağlantıyı kesmeden önce değişen dosyaları inceleyin.",
    "This project already has a different Carry connection. Review or roll back that setup before replacing it.": "Bu projenin zaten farklı bir Carry bağlantısı var. Değiştirmeden önce o kurulumu inceleyin ya da geri alın.",
    "The preview expired when the core restarted or the workspace changed. Preview the connection again.": "Çekirdek yeniden başladığı ya da çalışma alanı değiştiği için önizlemenin süresi doldu. Bağlantıyı yeniden önizleyin.",
    "The draft or its source changed. Select the decision again and review the new diff before accepting.": "Taslak ya da kaynağı değişti. Kararı yeniden seçin ve kabul etmeden önce yeni farkı inceleyin.",
    "The client CLI was not found. Install it or select its executable path.": "İstemci CLI'ı bulunamadı. Kurun ya da çalıştırılabilir dosyanın yolunu seçin.",
    "Update the client: Claude Code 2.1.196 or newer, or Codex CLI 0.153.4 or newer, is required.": "İstemciyi güncelleyin: Claude Code 2.1.196 veya üstü ya da Codex CLI 0.153.4 veya üstü gerekiyor.",
    "Codex hooks are disabled. Enable hooks in Codex before opting in to capture.": "Codex hook'ları kapalı. Kayda katılmadan önce Codex'te hook'ları açın.",
    "That folder already has notes. Choose an empty folder for a new vault, or add your existing notes folder as a source below.": "O klasörde zaten notlar var. Yeni not klasörü için boş bir klasör seçin ya da mevcut not klasörünüzü ekleyin.",
    "Choose a folder, not a file, for the new vault.": "Yeni not klasörü için dosya değil, klasör seçin.",
    "The vault folder changed after the preview. Preview again before creating the vault.": "Klasör bu arada değişti. Lütfen yeniden deneyin.",
    "This vault is connected read-only. Prompt capture needs a writable vault source.": "Bu not klasörü yalnız okunur bağlı. İstem kaydı için Carry'nin yazabildiği bir klasör gerekir.",
    "Choose a language and whether to record prompts, then preview again.": "Bir dil ve istemlerin kaydedilip kaydedilmeyeceğini seçip yeniden önizleyin.",
    "The key could not be saved in the Keychain. Paste it again; it must not be empty.": "Anahtar Anahtar Zinciri'ne kaydedilemedi. Yeniden yapıştırın; boş olmamalı.",
    "This is a read-only copy of a GitHub knowledge base. Change it on GitHub; Carry picks up the change at the next sync.": "Bu, GitHub bilgi bankasının salt okunur bir kopyası. Değişikliği GitHub'da yapın; Carry bir sonraki eşitlemede alır.",
    "This is your team's knowledge base; Carry only reads it. Change it in its folder with your assistant, by the team's rules, then commit and push.": "Bu, ekibinizin bilgi bankası; Carry yalnızca okur. Değişikliği asistanınızla o klasörde, ekibin kurallarına göre yapın; sonra commit edip push edin.",
    "Session recaps go to your own notes folder, and only the team's knowledge base is connected. Add your own notes in Settings › Note folders.": "Oturum özetleri sizin not klasörünüze yazılır; şu an yalnızca ekibin bilgi bankası bağlı. Kendi notlarınızı Ayarlar › Not klasörleri bölümünden ekleyin.",
    "This source folder is not available. Reconnect the drive or check the folder in Settings › Sources.": "Bu not klasörüne erişilemiyor. Diski yeniden bağlayın ya da Ayarlar › Not klasörleri'nden kontrol edin.",
    "That note no longer exists at this path. Refresh the vault list.": "Bu not artık bu yerde yok. Listeyi yenileyin.",
    "This file is too large to preview here. Open it in your editor.": "Bu dosya burada önizlemek için çok büyük. Editörünüzde açın.",
    "One of the values is outside its allowed range. Check the numbers and save again.": "Değerlerden biri izin verilen aralığın dışında. Sayıları kontrol edip yeniden kaydedin.",
    "Choose a valid time for the nightly harvest.": "Gecelik oturum özeti için geçerli bir saat seçin.",
    "Add a Markdown folder or vault in Settings › Sources first.": "Önce Ayarlar › Not klasörleri'nden bir not klasörü ekleyin.",
    "Semantic search · your assistant checks": "Akıllı",
    "Keyword search · your assistant checks": "Basit",
    "Accurate multilingual search": "Hassas çok dilli",
    "Choose or create a separate folder for Carry’s index and settings": "Carry'nin indeksi ve ayarları için ayrı bir klasör seçin ya da oluşturun",
    "Open a Carry workspace folder": "Bir Carry çalışma alanı klasörü açın",
    "No application could open this Markdown file. Choose a Markdown editor in Finder.": "Bu Markdown dosyasını açabilecek bir uygulama bulunamadı. Finder'da bir Markdown editörü seçin.",
    "Carry is finishing another background task (indexing or a download). Nothing was started; try again when the progress bar disappears.": "Carry arka planda başka bir işi bitiriyor (notları tarama ya da indirme). Hiçbir şey başlatılmadı; ilerleme çubuğu kaybolunca tekrar deneyin.",
    "Show in Vault": "Notlarda göster",
    "Your context, carried.": "Bağlamınız, yanınızda.",
    "Local Markdown. Decisions you can trace, review and correct.": "Yerel Markdown. İzleyebileceğiniz, inceleyebileceğiniz ve düzeltebileceğiniz kararlar.",
    "Start with a workspace": "Bir çalışma alanıyla başlayın",
    "Choose a separate folder for Carry’s settings and disposable index. Add your Markdown sources in Settings › Sources.": "Carry'nin ayarları ve silinebilir indeksi için ayrı bir klasör seçin. Markdown kaynaklarınızı Ayarlar › Kaynaklar'dan ekleyin.",
    "Notes stay on this Mac. Passages requested by Claude Code or Codex may reach the model you use there. Carry sends no analytics.": "Notlar bu Mac'te kalır. Claude Code ya da Codex'in istediği pasajlar orada kullandığınız modele ulaşabilir. Carry analiz verisi göndermez.",
    "Create workspace": "Çalışma alanı oluştur",
    "Open workspace": "Çalışma alanını aç",
    "Overview": "Genel bakış",
    "Add a Markdown folder or vault in Settings › Sources.": "Ayarlar › Kaynaklar'dan bir Markdown klasörü ya da vault ekleyin.",
    "Notes": "Notlar",
    "%@ searchable by your assistant": "%@ tanesi asistanınız tarafından aranabilir",
    "Changed this week": "Bu hafta değişen",
    "Most recent first": "En yeniler önce",
    "Inbox (+/)": "Gelen kutusu (+/)",
    "Captures waiting to be routed": "Yerleştirilmeyi bekleyen kayıtlar",
    "Drafts": "Taslaklar",
    "Notes marked draft: true": "draft: true işaretli notlar",
    "Index": "Arama",
    "Search": "Arama",
    "Change in Settings › Search": "Ayarlar › Arama'dan değiştirin",
    "Recently changed": "Son değişenler",
    "No notes found.": "Not bulunamadı.",
    "Folders": "Klasörler",
    "Open items from recent chats": "Son sohbetlerden açık işler",
    "No open items. Harvest drafts them from finished chats.": "Açık iş yok. Oturum özeti bunları biten sohbetlerden taslak olarak çıkarır.",
    "Recent decisions": "Son kararlar",
    "Recent commits (%d)": "Son commit'ler (%d)",
    "Open draft": "Taslağı aç",
    "Nightly harvest": "Gecelik oturum özeti",
    "Runs every evening at %@ · drafts in %@. Chats also harvest when they end.": "Her akşam %@'da çalışır · taslak dili: %@. Her sohbet bittiğinde de özetlenir.",
    "Not scheduled. Chats still harvest when they end if the client hooks are set up.": "Gecelik özet kapalı. Her sohbet bittiğinde yine de özetlenir.",
    "Run harvest now": "Oturum özetini şimdi çıkar",
    "Harvest started in the background. New drafts appear in the inbox (+/).": "Oturum özeti başladı. Yeni taslaklar Gelen kutusunda görünecek.",
    "Harvest settings": "Oturum özeti ayarları",
    "Filter by name, folder or summary": "Ada, klasöre ya da özete göre süz",
    "Show": "Göster",
    "All notes": "Tüm notlar",
    "Not indexed": "İndekslenmeyenler",
    "Sort": "Sırala",
    "Sort by date or name": "Tarihe ya da ada göre sırala",
    "%d notes": "%d not",
    "Draft": "Taslak",
    "Not indexed: excluded from search": "Aramaya dahil değil",
    "Select a note to read it here.": "Okumak için bir not seçin.",
    "Links between notes open in place. Edit in Obsidian or your editor; Carry refreshes its index when files change.": "Notlar arasındaki bağlantılar burada açılır. Düzenlemeyi Obsidian'da ya da editörünüzde yapın; dosyalar değişince Carry indeksini yeniler.",
    "draft": "taslak",
    "locked": "kilitli",
    "not indexed": "aramaya dahil değil",
    "indexed": "aranabilir",
    "modified ": "değişti: ",
    "Open in Obsidian": "Obsidian'da aç",
    "Open in editor": "Editörde aç",
    "Show in Finder": "Finder'da göster",
    "Copy path": "Yolu kopyala",
    "Properties (%d)": "Özellikler (%d)",
    "Linked from (%d)": "Bu nota bağlananlar (%d)",
    "Links to (%d)": "Verdiği bağlantılar (%d)",
    "Settings": "Ayarlar",
    "How Carry finds passages for Claude Code and Codex. Now: %@.": "Carry'nin Claude Code ve Codex için pasajları nasıl bulduğu. Şu an: %@.",
    "Search mode": "Arama modu",
    "Semantic search · your assistant checks (Ollama)": "Anlamsal arama · asistanınız kontrol eder (Ollama)",
    "Keyword search · your assistant checks (no download)": "Anahtar kelime araması · asistanınız kontrol eder (indirme yok)",
    "Accurate multilingual · local relevance model, 16 GB+ Macs": "Hassas çok dilli · yerel alaka değerlendirme modeli, 16 GB+ Mac'ler",
    "Embedding only · Qwen3 Embedding 0.6B": "Yalnız embedding · Qwen3 Embedding 0.6B",
    "Embedding only · Nomic Embed Text (legacy)": "Yalnız embedding · Nomic Embed Text (eski)",
    "Apply search mode": "Arama modunu uygula",
    "Switching search mode. Semantic modes download a model and rebuild the index; you can keep using Carry.": "Arama türü değiştiriliyor. Akıllı arama bir model indirip notlarınızı yeniden tarar; bu sırada Carry'yi kullanabilirsiniz.",
    "Results handed to your assistant": "Asistanınıza verilen sonuçlar",
    "Passages per search: %d": "Arama başına metin parçası: %d",
    "Character budget: %d": "Karakter bütçesi: %d",
    "Passages from one note: %d": "Bir nottan en fazla parça: %d",
    "Keeping the index fresh": "Aramayı güncel tutma",
    "Re-index automatically when notes change": "Notlar değişince aramayı kendiliğinden güncelle",
    "Check for changes every %d s": "Değişiklikleri %d sn'de bir kontrol et",
    "Sync GitHub sources every %d min": "GitHub klasörlerini %d dk'da bir eşitle",
    "Save changes": "Değişiklikleri kaydet",
    "Search settings saved. They apply to the next search.": "Arama ayarları kaydedildi. Bir sonraki aramada geçerli olur.",
    "Revert": "Geri al",
    "Carry reads finished Claude Code and Codex chats of your vault and drafts what deserves a note: decisions, facts, preferences and open items. Drafts land in the inbox (+/) for you to review; nothing is filed by itself.": "Carry, vault'unuzdaki biten Claude Code ve Codex sohbetlerini okur ve not olmayı hak edenleri taslak olarak çıkarır: kararlar, bilgiler, tercihler ve açık işler. Taslaklar incelemeniz için gelen kutusuna (+/) düşer; hiçbir şey kendiliğinden dosyalanmaz.",
    "Every evening": "Her akşam",
    "Harvest finished chats every evening": "Günün sohbetlerini her akşam özetle",
    "Time": "Saat",
    "Language of drafts": "Taslakların dili",
    "Save schedule": "Kaydet",
    "Nightly harvest scheduled.": "Gecelik oturum özeti ayarlandı.",
    "Nightly harvest turned off.": "Gecelik oturum özeti kapatıldı.",
    "Runs through launchd (%@) while you are logged in.": "Mac'inizde oturumunuz açıkken çalışır.",
    "When a chat ends": "Bir sohbet bittiğinde",
    "Claude Code and Codex call Carry when a chat in the vault ends, and the next chat starts with a short state pack of open items and decisions. These hooks are set up by `carry setup` or on the Clients tab; Codex asks you to approve each hook once.": "Not klasörünüzde bir sohbet bittiğinde Claude Code ve Codex Carry'ye haber verir; bir sonraki sohbet, açık işler ve kararlardan oluşan kısa bir özetle başlar. Bu otomatik kurulumla gelir (`carry setup`); Codex bunu ilk seferde bir kez onaylamanızı ister.",
    "Recent runs": "Son çalışmalar",
    "No runs logged yet.": "Henüz kayıtlı çalışma yok.",
    "Open full log": "Kaydın tamamını aç",
    "Show inbox": "Gelen kutusunu göster",
    "General": "Genel",
    "Language, workspace, index maintenance and diagnostics.": "Dil, çalışma alanı, indeks bakımı ve tanılama.",
    "Language": "Dil",
    "App language": "Uygulama dili",
    "Changes the app’s interface. Harvest drafts use the language set on the Harvest tab.": "Uygulamanın arayüzünü değiştirir. Oturum özetleri Oturum özeti sekmesindeki dili kullanır.",
    "Workspace": "Çalışma alanı",
    "Holds Carry’s settings and a disposable index. Your notes are never stored here.": "Carry'nin ayarlarını ve silinebilir indeksini tutar. Notlarınız asla burada saklanmaz.",
    "Open another workspace": "Başka bir çalışma alanı aç",
    "Create new workspace": "Yeni çalışma alanı oluştur",
    "Index and connection health": "Arama ve bağlantı durumu",
    "Retrieval provider": "Arama altyapısı",
    "Local MCP test": "Yerel MCP testi",
    "Rebuild index": "İndeksi yeniden oluştur",
    "Rebuilding the index in the background.": "Arama dizini arka planda yeniden oluşturuluyor.",
    "Test local MCP": "Yerel MCP'yi test et",
    "Probe provider": "Sağlayıcıyı yokla",
    "The local test checks Carry’s MCP server only. Client trust and capture are verified by the clients themselves.": "Bu test yalnız Carry'nin kendi bağlantı sunucusunu (MCP) kontrol eder. Asistanın onayı asistanın kendisinde yapılır.",
    "Diagnostics": "Tanılama",
    "Sources": "Kaynaklar",
    "The Markdown folders and GitHub repositories Carry searches. Removing a source never deletes its files.": "Carry'nin aradığı Markdown klasörleri ve GitHub repoları. Bir kaynağı kaldırmak dosyalarını asla silmez.",
    "Add a folder": "Klasör ekle",
    "Source ID (letters, numbers, hyphen)": "Kaynak kimliği (harf, rakam, tire)",
    "Allow Carry to write records in this folder": "Carry bu klasöre kayıt yazabilsin",
    "Choose folder and add": "Klasör seç ve ekle",
    "Choose an existing Markdown folder or create a Carry records folder": "Mevcut bir Markdown klasörü seçin ya da bir Carry kayıt klasörü oluşturun",
    "Source added. Indexing in the background.": "Kaynak eklendi. Arka planda indeksleniyor.",
    "Connect a GitHub knowledge base": "GitHub'daki bir bilgi tabanını bağla",
    "Choose a repository you can access. Carry keeps a read-only copy and checks for updates every five minutes while it is running.": "Erişiminiz olan bir repo seçin. Carry salt okunur bir kopya tutar ve çalışırken beş dakikada bir güncellemeleri kontrol eder.",
    "Sign in to GitHub": "GitHub'a giriş yap",
    "Load my repositories": "Repolarımı yükle",
    "Enter this code: ": "Bu kodu girin: ",
    "Copy code and open GitHub": "Kodu kopyala ve GitHub'ı aç",
    "Cancel sign-in": "Girişi iptal et",
    "Sign-in did not finish. Try again.": "Giriş tamamlanmadı. Tekrar deneyin.",
    "Repository": "Repo",
    "Select a repository": "Bir repo seçin",
    "Load more repositories": "Daha fazla repo yükle",
    "Repository URL or owner/repository": "Repo adresi ya da sahip/repo",
    "Source name": "Kısa ad",
    "Branch (default if blank)": "Dal (boşsa varsayılan)",
    "Knowledge folder (whole repo if blank)": "Bilgi klasörü (boşsa tüm repo)",
    "Connect and index": "Bağla ve tara",
    "Connecting your repository in the background.": "Reponuz arka planda bağlanıyor.",
    "GitHub remains the source of truth. Carry does not push changes to the repository.": "Doğruluk kaynağı GitHub olarak kalır. Carry repoya değişiklik göndermez.",
    "Create a personal vault": "Yeni not klasörü oluştur",
    "Start a personal knowledge vault in an empty folder: the operating guide for your assistant, templates, folders and a Git repository. Carry adds it as a source and connects Claude Code and Codex inside that folder. To use notes you already have, add their folder as a source instead.": "Boş bir klasörde yeni bir not klasörü başlatır: asistanınız için kılavuz, şablonlar ve düzenli alt klasörler. Carry onu ekler ve Claude Code ile Codex'i orada bağlar. Mevcut notlarınız için bunun yerine “Not klasörü ekle”yi kullanın.",
    "Language of your notes": "Notlarınızın dili",
    "Record my prompts in this vault (sources/carry) for later review": "Yazdıklarımı daha sonra incelemek için bu klasöre kaydet (sources/carry)",
    "Only your own prompts are recorded, never replies or tool output. Masking is best effort. Leave this off if you only want search.": "Yalnız sizin istemleriniz kaydedilir; yanıtlar ve araç çıktıları asla. Maskeleme elden geldiğince yapılır. Yalnız arama istiyorsanız kapalı bırakın.",
    "Choose an empty folder and preview": "Boş bir klasör seç ve önizle",
    "Choose or create an empty folder for your vault": "Notlarınız için boş bir klasör seçin ya da oluşturun",
    "%d files will be created. Nothing is written until you confirm.": "%d dosya oluşturulacak. Onaylayana kadar hiçbir şey yazılmaz.",
    "Create vault": "Not klasörünü oluştur",
    "Vault created at %@. Open this folder in Claude Code or Codex, approve the Carry server, then open it in Obsidian if you use it. Indexing runs in the background.": "Not klasörü oluşturuldu: %@. Bu klasörü Claude Code ya da Codex'te açın ve ilk seferde Carry'yi onaylayın.",
    "Cancel": "İptal",
    "read + write in carry/": "okuma + carry/ içine yazma",
    "read only": "salt okunur",
    "folder missing": "klasör yok",
    "Browse": "Göz at",
    "ago": "önce",
    "Sync now": "Şimdi eşitle",
    "Carry may write records (in a carry/ folder)": "Carry kayıt yazabilsin (carry/ klasörüne)",
    "Excluded paths or patterns, separated by commas": "Aramaya dahil edilmeyecek klasör ya da dosyalar, virgülle ayırın",
    "Excluded files stay visible in Vault but are never searched. Examples: +, x, workbench, *_index.md": "Hariç tutulan dosyalar Vault'ta görünür ama asla aranmaz. Örnekler: +, x, workbench, *_index.md",
    "Save": "Kaydet",
    "Source saved. Re-indexing in the background.": "Kaydedildi. Carry notları arka planda yeniden tarıyor.",
    "Show indexed files": "İndekslenen dosyaları göster",
    "Remove source…": "Kaynağı kaldır…",
    "%d files indexed": "%d dosya aranabilir",
    "Remove “%@” from Carry?": "Bu klasör Carry'den kaldırılsın mı?",
    "Remove source": "Klasörü kaldır",
    "Source removed. Its files were not touched.": "Klasör kaldırıldı. Dosyalarına dokunulmadı.",
    "Carry stops searching this source. Its folder and files stay exactly as they are.": "Carry bu klasörde aramayı bırakır. Klasör ve dosyalar olduğu gibi kalır.",
    "Search your knowledge": "Notlarınızda arayın",
    "Try a real question and inspect the passages your assistant will receive.": "Gerçek bir soru deneyin ve asistanınızın alacağı pasajları inceleyin.",
    "Ask a question in Turkish or English": "Türkçe ya da İngilizce bir soru yazın",
    "%@ candidates rejected": "%@ aday elendi",
    "No sufficiently relevant evidence found. Try a more specific question or check the included files.": "Bu soruyla yeterince ilgili bir not bulunamadı. Daha belirli bir soru deneyin.",
    "The index is not ready yet. Check the background task status.": "Arama henüz hazır değil; Carry notlarınızı tarıyor. Biraz sonra tekrar deneyin.",
    "Open this version on GitHub": "Bu sürümü GitHub'da aç",
    "Read in Vault": "Notlarda oku",
    "These are source passages. Check that they answer your question before relying on them.": "Bunlar notlarınızdan alınan parçalar. Güvenmeden önce sorunuzu gerçekten yanıtladıklarını kontrol edin.",
    "Clients": "İstemciler",
    "Connect Claude Code and Codex projects to Carry. Review exact project settings before applying; the client still controls its own trust approvals.": "Claude Code ve Codex projelerini Carry'ye bağlayın. Uygulamadan önce proje ayarlarını tam olarak inceleyin; güven onayları yine istemcinin elindedir.",
    "Project connection": "Proje bağlantısı",
    "Client": "Asistan",
    "No project selected": "Proje seçilmedi",
    "Choose project": "Proje seç",
    "Select the client’s project folder": "Asistanın açılacağı proje klasörünü seçin",
    "Client executable (optional; auto-detect by default)": "Asistan programının yolu (isteğe bağlı; normalde kendiliğinden bulunur)",
    "Write destination": "Kaydedilecek yer",
    "Choose a writable source": "Carry'nin yazabildiği bir klasör seçin",
    "Capture whole user prompts in this project": "Bu projede yazdıklarımın tamamını kaydet",
    "Only user prompts are captured. Replies and tool output are excluded. Masking is best effort. Each event becomes an unaccepted draft.": "Yalnız kullanıcı istemleri kaydedilir. Yanıtlar ve araç çıktıları hariçtir. Maskeleme elden geldiğince yapılır. Her olay kabul edilmemiş bir taslak olur.",
    "Allow this client to propose draft decisions": "Bu asistan karar taslağı önerebilsin",
    "Unchecked options leave existing opt-ins unchanged. Pausing configured capture also pauses this client’s proposals.": "İşaretlenmeyen seçenekler mevcut izinleri değiştirmez. Kaydı duraklatmak bu asistanın önerilerini de duraklatır.",
    "These files are project-local (.mcp.json / .claude or .codex). Their paths may appear in version control; inspect them before sharing your project.": "Bu dosyalar yalnız bu projeye aittir (.mcp.json / .claude ya da .codex). Projeyi paylaşmadan önce bunları kontrol edin.",
    "Preview connection changes": "Yapılacak değişiklikleri göster",
    "Exact changes · ": "Tam değişiklikler · ",
    "No changes": "Değişiklik yok",
    "Apply these changes": "Bu değişiklikleri uygula",
    "Capture capability": "Kayıt yeteneği",
    "Persisted capture": "Kalıcı kayıt",
    "Last successful event: ": "Son başarılı olay: ",
    "Open raw event": "Ham olayı aç",
    "Resume capture": "Kaydı sürdür",
    "Pause capture": "Kaydı duraklat",
    "Native test: restart the selected client, complete its project and hook approvals, then submit ‘Carry connection test — synthetic Cedar note.’ Refresh here. Only a persisted receipt counts as capture success.": "Test için: asistanı yeniden başlatın, istediği onayları verin ve ‘Carry connection test — synthetic Cedar note.’ yazıp gönderin. Sonra burada yenileyin.",
    "Roll back setup": "Kurulumu geri al",
    "Setup rolled back. Restart the client. Existing records are retained.": "Bağlantı geri alındı. Asistanı yeniden başlatın. Mevcut kayıtlar korunur.",
    "Activity": "Etkinlik",
    "Pending review only": "Yalnız inceleme bekleyenler",
    "Inspect captured event": "Kaydedilen olayı incele",
    "No decisions here yet. Connect a client to capture a draft.": "Burada henüz karar yok. Taslak kaydetmek için bir istemci bağlayın.",
    "Review": "İnceleme",
    "Review a decision": "Bir kararı inceleyin",
    "Select an event to inspect its source and proposed changes. Accepting commits only the exact revision you reviewed.": "Kaynağını ve önerilen değişiklikleri incelemek için bir olay seçin. Kabul etmek yalnız incelediğiniz revizyonu işler.",
    "Conflict: ": "Çakışma: ",
    "Corrects ": "Düzeltiyor: ",
    "Change from current decision": "Mevcut hâline göre değişiklik",
    "Open decision Markdown": "Öneri dosyasını aç",
    "Open source: ": "Kaynağı aç: ",
    "History stays on disk. If the draft or its target changes, acceptance is refused; reload the decision before reviewing again.": "Eski hâl diskte saklanır. Öneri ya da düzelttiği not bu arada değişirse kabul reddedilir; öneriyi yeniden açıp inceleyin.",
    "Accept this revision": "Bu öneriyi kabul et",
    "Reject draft": "Öneriyi reddet",
    "Revision ": "Revizyon ",
    "PRIVATE ALPHA · LOCAL": "ÖZEL ALFA · YEREL",
    "The background task was interrupted. Retry from Settings.": "Arka plandaki iş yarıda kaldı. Ayarlar'dan tekrar deneyin.",
    "Working locally…": "Çalışıyor…",
    "No workspace selected": "Kurulum yapılmadı",
    "Refresh": "Yenile",
    "%@ of %@ files": "%@ / %@ dosya",
    "%@ changed": "%@ değişti",
    "Not tested": "Test edilmedi",
    "passed": "geçti",
    "failed": "başarısız",
    "GitHub connected": "GitHub bağlı",
    "Fresh": "Hazır",
    "Stale": "Güncelleniyor",
    "Unavailable": "Hazır değil",
    "Preparing": "Hazırlanıyor",
    "Queued": "Sırada",
    "Checking Github": "GitHub kontrol ediliyor",
    "Downloading Github": "GitHub indiriliyor",
    "Downloading Model": "Model indiriliyor",
    "Downloading Reranker": "Sıralama modeli indiriliyor",
    "Indexing": "Notlar taranıyor",
    "Model Ready": "Model hazır",
    "Finished": "Bitti",
    "Failed": "Başarısız",
    "Harvest finished. New drafts, if any, are in the inbox (+/).": "Bitti. Yeni özet çıktıysa Gelen kutusunda.",
    "Harvest stopped with an error. See the log on the Harvest tab.": "Bir hata oluştu. Ayrıntı için Oturum özeti sekmesindeki kayda bakın.",
    "The open note was moved or deleted outside Carry, so it was closed.": "Açık not Carry dışında taşındığı ya da silindiği için kapatıldı.",
    "A harvest is already running.": "Zaten çalışıyor.",
    "Show all changes": "Tüm değişiklikleri göster",
    "The nightly harvest on this Mac belongs to another Carry workspace.": "Bu Mac'teki gecelik özet başka bir Carry kurulumuna ait.",
    "launchd has not loaded this job. Save the schedule again on the Harvest tab.": "Gecelik özet macOS tarafından başlatılmamış. Oturum özeti sekmesinden yeniden kaydedin.",
    "Harvest running…": "Oturum özeti çıkarılıyor…",
    "Waiting to be indexed": "Değişti; arama birazdan güncellenecek",
    "Showing %d of %d notes. Narrow the filter to see the rest.": "%d / %d not gösteriliyor. Kalanlar için aramayı daraltın.",
    "This vault has more files than Carry lists (20,000).": "Bu klasörde Carry'nin gösterebildiğinden (20.000) fazla dosya var.",
    "Back": "Geri",
    "Forward": "İleri",
    "Close note": "Notu kapat",
    "waiting to be indexed": "arama birazdan güncellenecek",
    "Unsaved changes": "Kaydedilmemiş değişiklikler",
    "Discard": "Vazgeç",
    "Draft language saved. It applies to every harvest: nightly, manual and at chat end.": "Taslak dili kaydedildi. Tüm oturum özetlerinde geçerli.",
    "Used by every harvest: nightly, manual and at chat end.": "Gecelik, elle başlatılan ve sohbet sonu tüm oturum özetlerinde kullanılır.",
    "The nightly harvest on this Mac belongs to another Carry workspace (%@). Saving here replaces it.": "Bu Mac'teki gecelik özet başka bir Carry kurulumuna ait (%@). Burada kaydederseniz onun yerini alır.",
    "Replace the other workspace’s nightly harvest?": "Diğer kurulumun gecelik özeti değiştirilsin mi?",
    "Replace": "Değiştir",
    "There is one nightly harvest per Mac user. The other workspace stops harvesting at night; its chat-end hooks keep working.": "Her Mac kullanıcısı için tek bir gecelik özet olabilir. Diğer kurulum geceleri özet çıkarmayı bırakır; sohbet sonu özetleri çalışmaya devam eder.",
    "Relevance %@": "Alaka puanı %@",
    "No decision proposals waiting for approval.": "Onay bekleyen karar önerisi yok.",
    "Proposals come from connected clients (carry_propose). Harvest drafts and draft notes live in the vault instead.": "Öneriler bağlı asistanlardan gelir. Oturum özetleri ve taslaklar ise Notlar sayfasında durur.",
    "Open vault drafts": "Taslakları aç",
    "Open inbox": "Gelen kutusunu aç",
    "Connect a client": "Asistan bağla",
    "meta.thing": "Kavram",
    "meta.person": "Kişi",
    "meta.statement": "Önerme",
    "meta.effort": "Çalışma",
    "meta.wiki-article": "Wiki makalesi",
    "meta.topic-index": "Konu dizini",
    "meta.source": "Kaynak",
    "meta.chat-raw": "Ham sohbet",
    "meta.daily": "Günlük",
    "meta.output": "Çıktı",
    "meta.memory": "Hafıza",
    "meta.stub": "Kısa not",
    "meta.on": "Aktif",
    "meta.ongoing": "Devam ediyor",
    "meta.simmering": "Demleniyor",
    "meta.sleeping": "Uykuda",
    "meta.public": "Herkese açık",
    "meta.personal": "Kişisel",
    "meta.private": "Özel",
    "meta.secret": "Gizli",
    "Custom configuration": "Özel ayar",
]

// Plainer English wording for keys whose original text uses internal terms.
let EN: [String: String] = [
    "Core stopped. Refresh to reconnect; check the result before repeating a write.": "Carry's background service stopped. Press Refresh to reconnect; if you were saving something, check it before trying again.",
    "Semantic search · your assistant checks": "Smart",
    "Keyword search · your assistant checks": "Simple",
    "Show in Vault": "Show in Notes",
    "Read in Vault": "Read in Notes",
    "Index": "Search",
    "Nightly harvest": "Nightly session recap",
    "Harvest started in the background. New drafts appear in the inbox (+/).": "Started. New recaps will appear in your Inbox.",
    "Harvest settings": "Session recap settings",
    "Not indexed: excluded from search": "Left out of search",
    "not indexed": "left out of search",
    "indexed": "searchable",
    "waiting to be indexed": "search updates in a moment",
    "Waiting to be indexed": "Changed; search updates in a moment",
    "Harvest finished chats every evening": "Recap the day's chats every evening",
    "Run harvest now": "Recap chats now",
    "Harvest running…": "Recapping chats…",
    "Harvest finished. New drafts, if any, are in the inbox (+/).": "Done. New recaps, if any, are in your Inbox.",
    "Harvest stopped with an error. See the log on the Harvest tab.": "Something went wrong. See the log on the Session recap tab.",
    "Runs every evening at %@ · drafts in %@. Chats also harvest when they end.": "Runs every evening at %@ · drafts in %@. Each chat is also recapped when it ends.",
    "Not scheduled. Chats still harvest when they end if the client hooks are set up.": "The nightly recap is off. Chats are still recapped when they end.",
    "Runs through launchd (%@) while you are logged in.": "Runs while you are logged in to your Mac.",
    "Create a personal vault": "Create a new notes folder",
    "Create vault": "Create notes folder",
    "Choose or create an empty folder for your vault": "Choose or create an empty folder for your notes",
    "Proposals come from connected clients (carry_propose). Harvest drafts and draft notes live in the vault instead.": "Proposals come from connected assistants. Session recaps and drafts are on the Notes page instead.",
    "Open vault drafts": "Open drafts",
    "Connect a client": "Connect an assistant",
    "The index is not ready yet. Check the background task status.": "Search is not ready yet; Carry is reading your notes. Try again in a moment.",
    "Fresh": "Ready",
    "Stale": "Updating",
    "Unavailable": "Not ready",
    "Indexing": "Reading notes",
    "Client": "Assistant",
    "Save schedule": "Save",
    "Choose a valid time for the nightly harvest.": "Choose a valid time for the nightly session recap.",
    "No open items. Harvest drafts them from finished chats.": "No open items. The session recap drafts them from finished chats.",
    "Nightly harvest scheduled.": "Nightly session recap scheduled.",
    "Nightly harvest turned off.": "Nightly session recap turned off.",
    "Changes the app’s interface. Harvest drafts use the language set on the Harvest tab.": "Changes the app’s interface. Session recaps use the language set on the Session recap tab.",
    "A harvest is already running.": "A recap is already running.",
    "The nightly harvest on this Mac belongs to another Carry workspace.": "The nightly recap on this Mac belongs to another Carry workspace.",
    "launchd has not loaded this job. Save the schedule again on the Harvest tab.": "launchd has not loaded this job. Save the schedule again on the Session recap tab.",
    "Draft language saved. It applies to every harvest: nightly, manual and at chat end.": "Draft language saved. It applies to every recap: nightly, by hand and at chat end.",
    "Used by every harvest: nightly, manual and at chat end.": "Used by every recap: nightly, by hand and at chat end.",
    "The nightly harvest on this Mac belongs to another Carry workspace (%@). Saving here replaces it.": "The nightly recap on this Mac belongs to another Carry workspace (%@). Saving here replaces it.",
    "Replace the other workspace’s nightly harvest?": "Replace the other workspace’s nightly recap?",
    "There is one nightly harvest per Mac user. The other workspace stops harvesting at night; its chat-end hooks keep working.": "There is one nightly recap per Mac user. The other workspace stops recapping at night; its chat-end hooks keep working.",
]
