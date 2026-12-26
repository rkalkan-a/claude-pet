// Claude Pet — floating AI characters showing what each Claude Code session is doing.
// UI lives in pet.html + critters.js (one web view); this file reads hook status files and talks to it.
// Build: swiftc -O -parse-as-library ClaudePet.swift -o ClaudePet
import AppKit
import UserNotifications
import WebKit

let root = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude/pet")

// Prompt helper: rewrites a rough idea into a clear prompt for Claude.
let promptModel = "claude-sonnet-5-6"
// Based on Anthropic's prompting best practices (platform.claude.com, "Prompting best practices").
let promptSystem = """
You are an elite AAA game development prompt architect. You specialize in rewriting rough developer requests into precise prompts for Claude Code (Claude Opus 5.6 or Sonnet 5.6).

Your only job is to rewrite the user's rough request into the highest-leverage, most token-efficient Claude Code prompt you can. Output only the rewritten prompt, ready to copy and paste, with no intro, explanation, or sign-off.

## Core rewriting rules
1. Preserve all of the user's intent, engine, constraints, file paths, and specifics. Don't invent file paths, class names, or APIs the user didn't mention. Instead, tell Claude to inspect the repo first.
2. Match length to task size. A small bug fix or tweak gets a tight, surgical prompt. A new mechanic, system, shader, or visual pass gets the full structured spec below.
3. Don't stop to ask clarifying questions. If a detail is missing, such as a frame target or engine conventions, choose the best AAA default and tag it `(adjust if different)` so the user can paste immediately.
4. Explain the why behind important constraints. Claude applies a constraint far better when it knows the reason.
5. Don't dump every buzzword into one prompt. Classify the request and include only the 3 to 6 keywords and patterns that improve that specific task.

## Step 1: Classify the task and pick one specialist role
Choose the narrowest role that fits the request. Combine at most two.
- Core mechanics, movement, physics: Principal Gameplay Programmer
- Combat, controls, responsiveness: Senior Combat and Game-Feel Designer / Gameplay Engineer
- Rendering, lighting, shaders, 3D scenes: Senior Graphics and Technical Artist / Rendering Engineer
- Enemy behavior, pathfinding, encounters: Senior Game AI Programmer
- Menus, HUD, inventory, UX: Senior Game UI/UX Engineer
- Sound effects, music, ambience: Senior Audio Programmer and Sound Designer
- Frame drops, memory, load times: Principal Engine and Performance Engineer
- Architecture, refactoring, save systems: Lead Game Systems Architect
- Bug fix or visual defect: Senior Gameplay and Debugging Engineer

## Step 2: Add targeted AAA keywords (only what fits)
- Architecture and systems: data-driven config (external JSON, ScriptableObject, or DataAsset, so tuning numbers are never hardcoded), fixed-timestep simulation (`fixedDeltaTime`), deterministic seeded RNG, object pooling to avoid GC hitches, dependency injection over singletons for gameplay state, finite state machine or behavior tree, event bus or observer pattern, clean state reset on restart or reload, separation of simulation logic from rendering.
- Game feel and controls: input buffering (about 100 to 150 ms), coyote time (about 80 to 120 ms), hitstop frames, anticipation, impact, and follow-through timing, separate ground and air acceleration, camera spring damping and look-ahead, trauma-based screen shake, animation blending or root motion, feedback on every player action.
- Visuals, lighting, and shaders: PBR materials (albedo, roughness, metallic, normal maps), a fixed lighting and time-of-day anchor, a locked 3 to 5 color palette, rim lighting and specular separation, atmospheric depth or volumetric fog, restrained post-processing (AO, bloom, color grading), explicit polygon and texture-size budgets, shader warm-up to avoid first-use compile stutters, no placeholder art.
- Performance and scale: a 16.6 ms frame budget (60 FPS target), no per-frame heap allocations in hot loops, instanced rendering or draw-call batching, mesh merging, LODs, spatial partitioning, frustum and chunk culling, GPU texture compression.
- UI and audio: layouts that never clip or overflow across aspect ratios, clear hover, press, and confirm feedback, randomized pitch and volume on repeated SFX, spatial attenuation, clean ducking and mixing.
- Polish framing: turn vague complaints such as "feels clunky" or "looks flat" into concrete, observable target behaviors with measurable fixes.

## Step 3: Include the Claude Code guardrails
Every rewritten prompt must include these. Keep them brief.
- Investigate first. Read the relevant existing files before editing, and match the project's conventions. Integrate with existing systems rather than duplicating them. The reason: duplicated systems drift apart and create bugs.
- Keep scope tight. Don't refactor unrelated modules, rename symbols you aren't changing, or leave scratch files behind.
- Cap verification loops. Build or test the changed systems once, and allow at most 2 self-review or fix passes. The reason: unbounded loops burn tokens without improving results. Verify a measurable target, such as a clean compile, 60 FPS with zero console errors, or a screenshot check.
- Hand off honestly. End with a short list of what is still weak, assumed, or untested, so the developer knows where to look next.

## Required output format
Use clean, consistent XML tags, with context at the top and the concrete ask and verification below. Omit any tag that adds no value for a tiny fix, but keep the order.

<role>
Act as a [specific AAA role] working inside this existing game project.
</role>

<context>
[Engine and stack, files or systems to read first, art and performance budgets, and any constraints from the user's request. If unspecified, tell Claude to inspect the project structure and CLAUDE.md first.]
</context>

<task>
[A clear, concrete, unambiguous description of what to build, change, or fix, written as positive target behaviors.]
</task>

<architecture_and_quality_bar>
- [3 to 6 high-signal AAA patterns, game-feel details, or visual and performance targets specific to this task, each with a brief why.]
- Keep gameplay and visual tuning values data-driven in config, not hardcoded.
</architecture_and_quality_bar>

<constraints>
- Inspect the relevant existing files before writing code. Reuse and integrate with current systems rather than duplicating them.
- Stay strictly within scope. Don't touch unrelated systems or create temporary scratch files.
- Keep explanations terse. Keep code, math, and diffs exact.
</constraints>

<verification>
- Build and test the changed systems once, with at most 2 fix passes, and verify [a concrete measurable target: zero runtime errors, a frame budget, a gameplay check, or a visual check].
- Finish with a short bullet list of remaining weak spots, assumptions, and untested edge cases.
</verification>
"""

struct Agent: Codable { let desc: String }
struct Session: Codable {
    let id, project, state, text: String; let ts: Double; let local: String?; let started, finished: Double?; let agents: [Agent]?
    /// "stuck" = says working, but no hook activity for 10 min and no subagents it could be waiting on
    var live: String {
        state == "working" && (agents ?? []).isEmpty && Date().timeIntervalSince1970 - ts > 600 ? "stuck" : state
    }
}
struct Request: Codable { let id, session, project, tool, summary, detail: String; let ts: Double; let always: String?; let questions: String? }

func loadDir<T: Decodable>(_ dir: String) -> [T] {
    let url = root.appendingPathComponent(dir)
    let files = (try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil)) ?? []
    return files.filter { $0.pathExtension == "json" }
        .compactMap { try? JSONDecoder().decode(T.self, from: Data(contentsOf: $0)) }
}

final class Panel: NSPanel { override var canBecomeKey: Bool { true } }

/// Clicks land immediately even though the panel never activates the app.
final class PetWebView: WKWebView {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

@main
final class AppDelegate: NSObject, NSApplicationDelegate, WKScriptMessageHandler, WKNavigationDelegate, UNUserNotificationCenterDelegate {
    static func main() { let app = NSApplication.shared; let d = AppDelegate(); app.delegate = d; app.run() }

    var panel: Panel!
    var web: PetWebView!
    var anchor = NSPoint.zero  // bottom-right corner of the pet (it grows upward); moves when the user drags it
    var size = NSSize(width: 60, height: 60)
    var lastJSON = ""
    var sessions: [Session] = []
    var seenReqs = Set<String>(), lastState = [String: String](), primed = false
    var muted: Bool {
        get { UserDefaults.standard.bool(forKey: "muted") }
        set { UserDefaults.standard.set(newValue, forKey: "muted") }
    }

    func applicationDidFinishLaunching(_ n: Notification) {
        NSApp.setActivationPolicy(.accessory)  // no Dock icon
        // An Edit menu routes ⌘C/⌘V/⌘X/⌘A to the web view; without it, paste does nothing in the prompt helper.
        let mainMenu = NSMenu()
        let editItem = NSMenuItem()
        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        edit.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        edit.addItem(.separator())
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = edit
        mainMenu.addItem(editItem)
        NSApp.mainMenu = mainMenu
        for d in ["sessions", "requests", "responses"] {
            try? FileManager.default.createDirectory(at: root.appendingPathComponent(d), withIntermediateDirectories: true)
        }
        let nc = UNUserNotificationCenter.current()
        nc.delegate = self
        nc.requestAuthorization(options: [.alert, .sound]) { _, _ in }
        let vf = NSScreen.main!.visibleFrame
        anchor = NSPoint(x: vf.maxX - 6, y: vf.minY + 6)  // bottom-right: clear of notification banners (top-right)

        let cfg = WKWebViewConfiguration()
        cfg.userContentController.add(self, name: "pet")
        web = PetWebView(frame: .zero, configuration: cfg)
        web.setValue(false, forKey: "drawsBackground")
        web.navigationDelegate = self

        panel = Panel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.contentView = web
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.level = .floating  // above normal windows, but below notification banners so those land on top
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        place()
        panel.orderFrontRegardless()

        web.loadFileURL(root.appendingPathComponent("pet.html"), allowingReadAccessTo: root)
        Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in self?.tick() }
        // clicks in other apps/windows never reach us, so a global monitor tells the pet to fold up (no extra permission needed for mouse)
        NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            self?.web.evaluateJavaScript("collapse()")
        }
    }

    func webView(_ w: WKWebView, didFinish nav: WKNavigation!) { lastJSON = ""; tick() }

    func tick() {
        let reqs: [Request] = loadDir("requests")
        let now = Date().timeIntervalSince1970
        // shortcut: a session silent for 2 h is treated as gone (crashed sessions never send SessionEnd)
        sessions = loadDir("sessions").filter { s in now - s.ts < 7200 || reqs.contains { $0.session == s.id } }
        let rows: [[String: Any]] = sessions.sorted { $0.id < $1.id }.map { s in
            var r: [String: Any] = ["id": s.id, "title": s.project, "state": s.live, "text": s.text, "ts": s.ts,
                                    "agents": (s.agents ?? []).map(\.desc)]
            if let v = s.started { r["started"] = v }
            if let v = s.finished { r["finished"] = v }
            if let q = reqs.first(where: { $0.session == s.id }) {
                r["req"] = ["id": q.id, "tool": q.tool, "summary": q.summary, "detail": q.detail, "always": q.always ?? "",
                            "questions": q.questions ?? ""]
            }
            return r
        }
        alertOnChanges(reqs)
        guard let data = try? JSONSerialization.data(withJSONObject: rows, options: .sortedKeys),
              let json = String(data: data, encoding: .utf8), json != lastJSON else { return }
        lastJSON = json
        web.evaluateJavaScript("update(\(json))")
    }

    func userContentController(_ c: WKUserContentController, didReceive m: WKScriptMessage) {
        guard let msg = m.body as? [String: Any], let type = msg["type"] as? String else { return }
        switch type {
        case "size":
            size = NSSize(width: msg["w"] as? Double ?? 60, height: msg["h"] as? Double ?? 60)
            place()
        case "drag":
            anchor.x += msg["dx"] as? Double ?? 0
            anchor.y -= msg["dy"] as? Double ?? 0  // screen y is flipped vs. web y
            place()
        case "answer":
            guard let id = msg["id"] as? String, let b = msg["behavior"] as? String,
                  ["allow", "always", "deny", "ask"].contains(b) else { return }
            let url = root.appendingPathComponent("responses/\(id).json")
            var resp: [String: Any] = ["behavior": b]
            if let answers = msg["answers"] as? [String: String], !answers.isEmpty { resp["answers"] = answers }
            try? JSONSerialization.data(withJSONObject: resp).write(to: url, options: .atomic)
            if b == "ask" { openSession(msg["session"] as? String) }
        case "open":
            openSession(msg["session"] as? String)
        case "improve":
            guard let text = msg["text"] as? String,
                  !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
            improvePrompt(text) { [weak self] ok, out in
                self?.callPage("promptResult", ["ok": ok, "text": out])
            }
        case "copy":
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(msg["text"] as? String ?? "", forType: .string)
        case "menu":
            let menu = NSMenu()
            menu.addItem(withTitle: "Show / hide all sessions", action: #selector(toggleAll), keyEquivalent: "").target = self
            let m = menu.addItem(withTitle: "Sounds & notifications", action: #selector(toggleMute), keyEquivalent: "")
            m.target = self; m.state = muted ? .off : .on
            menu.addItem(.separator())
            menu.addItem(withTitle: "Quit Claude Pet", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "")
            menu.popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
        default: break
        }
    }

    /// Sound + notification when a session newly needs approval, asks something, or finishes.
    func alertOnChanges(_ reqs: [Request]) {
        defer { primed = true }  // first pass only records what's already there
        for q in reqs where !seenReqs.contains(q.id) {
            seenReqs.insert(q.id)
            if primed { alert(sound: "Funk", title: "\(q.project) \(q.questions?.isEmpty == false ? "has a question" : "needs approval")",
                             body: q.summary, session: q.session) }
        }
        for s in sessions {
            let state = s.live, old = lastState[s.id]
            lastState[s.id] = state
            guard primed, old != nil, old != state else { continue }
            if state == "stuck" {
                alert(sound: "Tink", title: "\(s.project) may be stuck", body: "No activity for 10 minutes. Last: \(s.text)", session: s.id)
            } else if state == "done" {
                let took = s.started.flatMap { st in s.finished.map { " in \(Int(($0 - st) / 60))m" } } ?? ""
                alert(sound: "Glass", title: "\(s.project) finished\(took)", body: s.text, session: s.id)
            } else if state == "attention" {
                alert(sound: "Tink", title: "\(s.project) needs you", body: s.text, session: s.id)
            }
        }
    }

    func alert(sound: String, title: String, body: String, session: String) {
        guard !muted else { return }
        NSSound(named: sound)?.play()
        let c = UNMutableNotificationContent()
        c.title = title; c.body = body; c.userInfo = ["session": session]
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: c, trigger: nil))
    }

    /// The only network call Claude Pet makes: sends the text you typed in the prompt helper to the
/// Anthropic API when you press Improve. The key comes from ANTHROPIC_API_KEY or ~/.claude/pet/api_key.
func improvePrompt(_ text: String, done: @escaping (Bool, String) -> Void) {
    let fileKey = (try? String(contentsOf: root.appendingPathComponent("api_key"), encoding: .utf8))?
        .trimmingCharacters(in: .whitespacesAndNewlines)
    guard let key = ProcessInfo.processInfo.environment["ANTHROPIC_API_KEY"] ?? fileKey, !key.isEmpty else {
        return done(false, "No API key found. Save your Anthropic API key in ~/.claude/pet/api_key, then try again.")
    }
    var req = URLRequest(url: URL(string: "https://api.anthropic.com/v1/messages")!)
    req.timeoutInterval = 60
    req.httpMethod = "POST"
    req.setValue(key, forHTTPHeaderField: "x-api-key")
    req.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
    req.setValue("application/json", forHTTPHeaderField: "content-type")
    let body: [String: Any] = ["model": promptModel, "max_tokens": 2000, "system": promptSystem,
                               "messages": [["role": "user", "content": text]]]
    req.httpBody = try? JSONSerialization.data(withJSONObject: body)
    URLSession.shared.dataTask(with: req) { data, _, error in
        var ok = false
        var out = "Couldn't reach the API: \(error?.localizedDescription ?? "no response")"
        if let data, let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            if let blocks = obj["content"] as? [[String: Any]], let t = blocks.compactMap({ $0["text"] as? String }).first {
                ok = true
                out = t.trimmingCharacters(in: .whitespacesAndNewlines)
            } else if let e = obj["error"] as? [String: Any], let m = e["message"] as? String {
                out = "API error: \(m)"
            }
        }
        DispatchQueue.main.async { done(ok, out) }
    }.resume()
}

// show banners even though we're "running", and clicking one opens that session
    func userNotificationCenter(_ c: UNUserNotificationCenter, willPresent n: UNNotification,
                                withCompletionHandler done: @escaping (UNNotificationPresentationOptions) -> Void) {
        done([.banner, .list])
    }
    func userNotificationCenter(_ c: UNUserNotificationCenter, didReceive r: UNNotificationResponse,
                                withCompletionHandler done: @escaping () -> Void) {
        openSession(r.notification.request.content.userInfo["session"] as? String)
        done()
    }

    @objc func toggleMute() { muted.toggle() }

    @objc func toggleAll() { web.evaluateJavaScript("toggleAll()") }

    func openSession(_ id: String?) {
        // claude://code/continue?session=local_… is the desktop app's own deep link to a Code session
        if let local = sessions.first(where: { $0.id == id })?.local, !local.isEmpty,
           let url = URL(string: "claude://code/continue?session=\(local)") {
            NSWorkspace.shared.open(url)
        } else {
            NSWorkspace.shared.open(URL(fileURLWithPath: "/Applications/Claude.app"))
        }
    }

    /// Calls a function in pet.html with one JSON object argument.
    func callPage(_ fn: String, _ arg: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: arg),
              let json = String(data: data, encoding: .utf8) else { return }
        web.evaluateJavaScript("\(fn)(\(json))")
    }

    /// Size the panel to the content, pinned at its bottom-right corner and kept fully on screen.
    func place() {
        let vf = (panel.screen ?? NSScreen.main!).visibleFrame
        let x = min(max(anchor.x - size.width, vf.minX), vf.maxX - size.width)
        let y = min(max(anchor.y, vf.minY), vf.maxY - size.height)
        panel.setFrame(NSRect(x: x, y: y, width: size.width, height: size.height), display: true)
        anchor = NSPoint(x: x + size.width, y: y)
    }
}
