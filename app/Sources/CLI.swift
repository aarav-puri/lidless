// The `lidless` command line tool. Same binary as the app, picked by its arguments.
import AppKit
import Foundation

enum CLI {
    static let usage = """
    usage:
      lidless run -- <command> [args...]   keep the Mac awake until the command exits
      lidless status                       show what Lidless is holding for
      lidless hook start|stop [agent]      used by the Claude Code, Codex and Antigravity hooks

    """

    /// Returns an exit code, or nil when the arguments mean "launch the app".
    static func main(_ args: [String]) -> Int32? {
        guard let command = args.first else { return nil }
        switch command {
        case "run": return runCommand(Array(args.dropFirst()))
        case "status": return status()
        case "hook": return hook(args.dropFirst().first ?? "", agent: args.count > 2 ? args[2] : "claude")
        case "--self-test": return SelfTest.run()
        case "--render-icons":
            for (name, st) in [("waiting", StatusIcon.State.waiting), ("working", .working), ("paused", .paused)] {
                let img = StatusIcon.image(st)
                let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 160, pixelsHigh: 144, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
                NSGraphicsContext.saveGraphicsState(); NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
                NSColor.white.setFill(); NSRect(x: 0, y: 0, width: 160, height: 144).fill()
                img.draw(in: NSRect(x: 0, y: 0, width: 160, height: 144)); NSGraphicsContext.restoreGraphicsState()
                try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: (args.count > 1 ? args[1] : ".") + "/status-\(name).png"))
            }
            return 0
        case "help", "--help", "-h": print(usage, terminator: ""); return 0
        default:
            if command.hasPrefix("-psn") || command.hasPrefix("-NS") || command.hasPrefix("-Apple") { return nil }
            FileHandle.standardError.write(Data(usage.utf8)); return 64
        }
    }

    // MARK: hook

    /// Agent hook. Start events open a hold for the session; Stop, Interrupt and SessionEnd end it.
    static func hook(_ action: String, agent: String) -> Int32 {
        let target = HookTarget.target(for: agent)
        let input = FileHandle.standardInput.readDataToEndOfFile()
        let json = (try? JSONSerialization.jsonObject(with: input)) as? [String: Any] ?? [:]
        let session = (json["session_id"] as? String) ?? (json["conversationId"] as? String) ?? "pid-\(agentAncestor())"
        let id = "\(target.key)-" + session
        HookSeen.mark(target.key)
        switch action {
        case "start":
            let old = HoldStore.live().first { $0.id == id }
            // Only record the session. Lidless acts on it if the app is open, but a hook never opens the app.
            HoldStore.write(Hold(id: id, pid: agentAncestor(), label: target.label, kind: "hook",
                                 started: old?.started ?? Date().timeIntervalSince1970))
        case "stop":
            HoldStore.remove(id: id)
        default: break
        }
        if case .named = target.format { print("{}") }
        return 0
    }

    // MARK: run

    static func runCommand(_ raw: [String]) -> Int32 {
        var args = raw
        if args.first == "--" { args.removeFirst() }
        guard !args.isEmpty else { FileHandle.standardError.write(Data(usage.utf8)); return 64 }

        let id = "run-\(getpid())"
        HoldStore.write(Hold(id: id, pid: getpid(), label: (args[0] as NSString).lastPathComponent, kind: "run",
                             started: Date().timeIntervalSince1970))
        launchAppIfNeeded()
        defer { HoldStore.remove(id: id) }

        // Ctrl-C goes to the child (same process group). The parent waits so it can always clean up.
        signal(SIGINT, SIG_IGN); signal(SIGQUIT, SIG_IGN)
        var attr: posix_spawnattr_t? = nil
        posix_spawnattr_init(&attr)
        var defaults = sigset_t()
        sigemptyset(&defaults); sigaddset(&defaults, SIGINT); sigaddset(&defaults, SIGQUIT); sigaddset(&defaults, SIGTERM)
        posix_spawnattr_setsigdefault(&attr, &defaults)
        posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETSIGDEF))
        defer { posix_spawnattr_destroy(&attr) }

        let argv: [UnsafeMutablePointer<CChar>?] = args.map { strdup($0) } + [nil]
        defer { argv.forEach { free($0) } }
        var child: pid_t = 0
        let rc = posix_spawnp(&child, args[0], nil, &attr, argv, environ)
        guard rc == 0 else {
            FileHandle.standardError.write(Data("lidless: \(args[0]): \(String(cString: strerror(rc)))\n".utf8))
            return 127
        }
        var status: Int32 = 0
        while waitpid(child, &status, 0) == -1 && errno == EINTR {}
        let sig = status & 0x7f
        return sig == 0 ? (status >> 8) & 0xff : 128 + sig
    }

    // MARK: status

    static func status() -> Int32 {
        let holds = HoldStore.live()
        let running = !NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).isEmpty
        print("Lidless app: \(running ? "running" : "not running")")
        print("Lid sleep: \(Power.lidSleepDisabled ? "disabled (awake)" : "normal")")
        if holds.isEmpty { print("Holds: none") }
        for h in holds { print("  \(h.label)  pid \(h.pid)  since \(DateFormatter.localizedString(from: h.startedDate, dateStyle: .none, timeStyle: .short))") }
        return 0
    }

    static let bundleID = "app.personal.lidless"

    static func launchAppIfNeeded() {
        guard ProcessInfo.processInfo.environment["LIDLESS_HOME"] == nil,
              NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).isEmpty else { return }
        run("/usr/bin/open", ["-g", "-b", bundleID])
    }
}

// MARK: - Self-test

enum SelfTest {
    static var failures = 0

    static func check(_ ok: Bool, _ what: String) {
        if !ok { failures += 1; print("FAIL: \(what)") }
    }

    static func run() -> Int32 {
        // Agent matching.
        check(Agents.match("/Users/a/.local/bin/claude --dangerously-skip-permissions") == "claude", "native claude")
        check(Agents.match("node /opt/homebrew/bin/claude") == "claude", "node claude")
        check(Agents.match("/opt/homebrew/bin/node /opt/homebrew/lib/node_modules/@google/gemini-cli/dist/gemini.js") == "gemini", "gemini js")
        check(Agents.match("codex exec fix the tests") == "codex", "codex")
        check(Agents.match("/usr/local/bin/agy -p fix tests") == "antigravity", "agy cli")
        check(Agents.match("node /opt/homebrew/bin/agy") == "antigravity", "node agy")
        check(Agents.match("antigravity") == "antigravity", "antigravity")
        check(Agents.match("python3 -m pip install aider") == nil, "python flags skipped")
        check(Agents.match("/Applications/Claude.app/Contents/MacOS/Claude") == nil, "Claude desktop is not an agent")
        check(Agents.match("/usr/bin/vim notes.txt") == nil, "vim")
        check(Agents.match("/Users/a/.local/bin/claude --chrome-native-host") == nil, "chrome bridge ignored")

        // ps parsing and tree CPU.
        let ps = """
          100     1   0.5 /Users/a/.local/bin/claude
          101   100  12.0 /bin/zsh -c npm test
          102   101   30,5 node jest
          200     1   0.0 codex
          201   200   0.0 codex --child
          300     1   0.0 /usr/bin/vim
        """
        let procs = Agents.parsePS(ps)
        check(procs.count == 6, "parse ps (\(procs.count))")
        let agents = findAgents(in: procs)
        check(agents.count == 2, "wrapper deduped (\(agents.count))")
        if let c = agents.first(where: { $0.key == "claude" }) { check(abs(c.treeCPU - 43.0) < 0.01, "tree cpu \(c.treeCPU)") }
        else { check(false, "claude found") }

        // Hold files, in a scratch directory.
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("lidless-selftest-\(getpid())")
        Paths.support = tmp
        defer { try? FileManager.default.removeItem(at: tmp) }
        HoldStore.write(Hold(id: "claude-abc/../x", pid: getpid(), label: "Claude Code", kind: "hook", started: 1))
        HoldStore.write(Hold(id: "dead", pid: 999_999, label: "gone", kind: "run", started: 2))
        let live = HoldStore.live()
        check(live.count == 1 && live.first?.label == "Claude Code", "live holds (\(live.count))")
        check(!FileManager.default.fileExists(atPath: HoldStore.url(for: "dead").path), "dead hold removed")
        check(HoldStore.url(for: "claude-abc/../x").lastPathComponent == "claude-abc____x.json", "hold ids are sanitised")
        HoldStore.remove(id: "claude-abc/../x")
        check(HoldStore.live().isEmpty, "hold removed")

        // Sudoers rule passes visudo and allows nothing beyond the two pmset commands.
        let line = Power.sudoersLine(user: "someone")
        check(line == "someone ALL=(root) NOPASSWD: /usr/bin/pmset -a disablesleep 1, /usr/bin/pmset -a disablesleep 0\n", "sudoers line")
        let rule = tmp.appendingPathComponent("rule")
        try? line.write(to: rule, atomically: true, encoding: .utf8)
        check(Lidless_run("/usr/sbin/visudo", ["-cf", rule.path]).status == 0, "visudo accepts rule")

        // Claude settings merge keeps other hooks and is idempotent.
        let settings: [String: Any] = ["model": "opus", "hooks": ["Stop": [["hooks": [["type": "command", "command": "say done"]]]]]]
        let merged = Hooks.merged(settings, binary: "/Applications/Lidless.app/Contents/MacOS/Lidless", install: true)
        let twice = Hooks.merged(merged, binary: "/Applications/Lidless.app/Contents/MacOS/Lidless", install: true)
        check(Hooks.isInstalled(in: merged), "hooks installed")
        check(StatusIcon.image(.working).isTemplate, "status icon")
        check(((twice["hooks"] as? [String: Any])?["Stop"] as? [Any])?.count == 2, "stop hooks idempotent")
        check(((twice["hooks"] as? [String: Any])?["UserPromptSubmit"] as? [Any])?.count == 1, "prompt hook once")
        let removed = Hooks.merged(twice, binary: "x", install: false)
        check(!Hooks.isInstalled(in: removed), "hooks removed")
        let codex = Hooks.merged([:], binary: "/A/Lidless.app/Contents/MacOS/Lidless", install: true, target: .codex)
        check(Hooks.isInstalled(in: codex, target: .codex), "codex hooks")
        check(((codex["hooks"] as? [String: Any])?["Interrupt"] as? [[String: Any]])?.first.map { "\($0)".contains("hook stop codex") } == true, "codex command")

        // Antigravity hooks: top-level named entry with flat handler arrays, preserving other hooks.
        let agyExisting: [String: Any] = ["other": ["Stop": [["type": "command", "command": "echo hi"]]]]
        let agy = Hooks.merged(agyExisting, binary: "/A/Lidless.app/Contents/MacOS/Lidless", install: true, target: .antigravity)
        let agyTwice = Hooks.merged(agy, binary: "/A/Lidless.app/Contents/MacOS/Lidless", install: true, target: .antigravity)
        check(Hooks.isInstalled(in: agy, target: .antigravity), "antigravity hooks")
        check(((agyTwice["lidless"] as? [String: Any])?["PreInvocation"] as? [[String: Any]])?.count == 1, "antigravity start idempotent")
        check(((agyTwice["lidless"] as? [String: Any])?["Stop"] as? [[String: Any]])?.first?["command"] as? String == "'/A/Lidless.app/Contents/MacOS/Lidless' hook stop antigravity", "antigravity stop command")
        let agyRemoved = Hooks.merged(agyTwice, binary: "x", install: false, target: .antigravity)
        check(!Hooks.isInstalled(in: agyRemoved, target: .antigravity), "antigravity hooks removed")
        check(agyRemoved["other"] != nil, "antigravity other hooks kept")

        // Codex feature flag.
        check(CodexFeature.withFlag("model = \"x\"\n\n[features]\nmemories = true\n") == "model = \"x\"\n\n[features]\ncodex_hooks = true\nmemories = true\n", "flag into features")
        check(CodexFeature.withFlag("[features]\ncodex_hooks = false\n") == "[features]\ncodex_hooks = true\n", "flag flipped")
        check(CodexFeature.withFlag("model = \"x\"") == "model = \"x\"\n\n[features]\ncodex_hooks = true\n", "features table appended")
        check(CodexFeature.enabled(in: "[features]\ncodex_hooks = true\n[other]\n"), "flag detected")
        check(!CodexFeature.enabled(in: "[other]\ncodex_hooks = true\n"), "flag only under features")
        check(((removed["hooks"] as? [String: Any])?["Stop"] as? [Any])?.count == 1, "other hooks kept")
        check(removed["model"] as? String == "opus", "other settings kept")

        print(failures == 0 ? "self-test passed" : "self-test failed: \(failures)")
        return failures == 0 ? 0 : 1
    }
}

// Disambiguates the free function from `SelfTest.run`.
@discardableResult
func Lidless_run(_ path: String, _ args: [String]) -> (status: Int32, output: String) { run(path, args) }
