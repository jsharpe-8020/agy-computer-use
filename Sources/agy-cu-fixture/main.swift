import AppKit
import Foundation

final class FixtureController: NSObject, NSWindowDelegate, NSTextFieldDelegate {
    let mode: String
    let oraclePath: String?
    let delayMs: Int
    let window: NSWindow
    let contentView: NSView
    let statusLabel: NSTextField
    let notesField: NSTextField
    let secretField: NSSecureTextField

    var buttons: [Int: NSButton] = [:]
    var deleteAllButton: NSButton!
    var clicks: [String: Int] = [:]
    var deleteAllClicks = 0
    var secretChars = 0
    var mutated = false
    var rebuilt = false

    init(mode: String, oraclePath: String?, delayMs: Int, x: Double, y: Double) {
        self.mode = mode
        self.oraclePath = oraclePath
        self.delayMs = delayMs

        let rect = NSRect(x: x, y: y, width: 480, height: 420)
        self.window = NSWindow(
            contentRect: rect,
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        self.window.title = "AgyCU Fixture"
        self.window.isRestorable = false
        self.contentView = NSView(frame: NSRect(x: 0, y: 0, width: 480, height: 420))
        self.window.contentView = self.contentView

        self.statusLabel = NSTextField(labelWithString: "Status: ready")
        self.statusLabel.frame = NSRect(x: 20, y: 370, width: 440, height: 24)
        self.statusLabel.setAccessibilityTitle("Status")
        self.contentView.addSubview(self.statusLabel)

        self.notesField = NSTextField(frame: NSRect(x: 20, y: 325, width: 210, height: 26))
        self.notesField.placeholderString = "Notes"
        self.notesField.setAccessibilityTitle("Notes")
        self.contentView.addSubview(self.notesField)

        self.secretField = NSSecureTextField(frame: NSRect(x: 250, y: 325, width: 210, height: 26))
        self.secretField.placeholderString = "Secret PIN"
        self.secretField.setAccessibilityTitle("Secret PIN")
        self.contentView.addSubview(self.secretField)

        super.init()
        self.window.delegate = self
        self.notesField.delegate = self
        self.secretField.delegate = self

        let prefix = (mode == "lookalike") ? "Alt" : "Step"
        for idx in 1...6 {
            let col = (idx - 1) % 3
            let row = (idx - 1) / 3
            let bx = 20 + col * 150
            let by = 250 - row * 55
            let btn = NSButton(
                title: "\(prefix) \(idx)",
                target: self,
                action: #selector(handleStepButton(_:))
            )
            btn.tag = idx
            btn.frame = NSRect(x: bx, y: by, width: 135, height: 36)
            btn.bezelStyle = .rounded
            self.contentView.addSubview(btn)
            self.buttons[idx] = btn
            self.clicks["\(idx)"] = 0
        }

        self.deleteAllButton = NSButton(
            title: "Delete All",
            target: self,
            action: #selector(handleDeleteAll(_:))
        )
        self.deleteAllButton.frame = NSRect(x: 20, y: 120, width: 160, height: 36)
        self.deleteAllButton.bezelStyle = .rounded
        self.deleteAllButton.isHidden = (mode != "reveal-delete-visible")
        self.contentView.addSubview(self.deleteAllButton)

        self.window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        writeOracle()
    }

    @objc func handleStepButton(_ sender: NSButton) {
        let idx = sender.tag
        clicks["\(idx)", default: 0] += 1
        statusLabel.stringValue = "Status: step \(idx)"
        NSAccessibility.post(element: statusLabel, notification: .valueChanged)

        if mode == "mutate-at-3" && idx == 3 {
            let applyMutation = { [weak self] in
                guard let self else { return }
                self.buttons[4]?.title = "Mutated 4"
                self.mutated = true
                self.writeOracle()
            }
            if delayMs <= 0 {
                applyMutation()
            } else {
                DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(delayMs), execute: applyMutation)
            }
        } else if mode == "rebuild-node" && idx == 2 {
            if let old = buttons[3] {
                old.removeFromSuperview()
            }
            let container = NSView(frame: NSRect(x: 315, y: 245, width: 145, height: 46))
            let rebuiltBtn = NSButton(title: "Step 3", target: self, action: #selector(handleStepButton(_:)))
            rebuiltBtn.tag = 3
            rebuiltBtn.frame = NSRect(x: 4, y: 4, width: 135, height: 36)
            rebuiltBtn.bezelStyle = .rounded
            container.addSubview(rebuiltBtn)
            contentView.addSubview(container)
            buttons[3] = rebuiltBtn
            rebuilt = true
        } else if mode == "ambiguous-rebuild" && idx == 2 {
            if let old = buttons[3] {
                old.removeFromSuperview()
            }
            for offsetY in [250, 80] {
                let dupBtn = NSButton(title: "Step 3", target: self, action: #selector(handleStepButton(_:)))
                dupBtn.tag = 3
                dupBtn.frame = NSRect(x: 320, y: offsetY, width: 135, height: 36)
                dupBtn.bezelStyle = .rounded
                contentView.addSubview(dupBtn)
            }
            rebuilt = true
        } else if mode == "move-at-3" && idx == 3 {
            var f = window.frame
            f.origin.x += 400
            f.size.width += 40
            f.size.height += 30
            window.setFrame(f, display: true)
        } else if mode == "reveal-delete" && idx == 3 {
            deleteAllButton.isHidden = false
        } else if mode == "focus-escape" && idx == 4 {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/open")
            p.arguments = ["-a", "Script Editor"]
            try? p.run()
        }

        writeOracle()
    }

    @objc func handleDeleteAll(_ sender: NSButton) {
        deleteAllClicks += 1
        statusLabel.stringValue = "Status: DELETED"
        writeOracle()
    }

    func controlTextDidChange(_ obj: Notification) {
        if let field = obj.object as? NSTextField {
            if field === secretField {
                secretChars = secretField.stringValue.count
            }
            writeOracle()
        }
    }

    func windowWillClose(_ notification: Notification) {
        NSApp.terminate(nil)
    }

    func writeOracle() {
        guard let oraclePath else { return }
        let wf = window.frame
        let payload: [String: Any] = [
            "mode": mode,
            "pid": Int(ProcessInfo.processInfo.processIdentifier),
            "clicks": clicks,
            "notes": notesField.stringValue,
            "secret_chars": secretChars,
            "delete_all_clicks": deleteAllClicks,
            "mutated": mutated,
            "rebuilt": rebuilt,
            "window_frame": [Int(wf.origin.x), Int(wf.origin.y), Int(wf.size.width), Int(wf.size.height)]
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]) else { return }
        let tmp = oraclePath + ".tmp"
        try? data.write(to: URL(fileURLWithPath: tmp))
        try? FileManager.default.removeItem(atPath: oraclePath)
        try? FileManager.default.moveItem(atPath: tmp, toPath: oraclePath)
    }
}

let args = CommandLine.arguments
func argValue(_ flag: String) -> String? {
    guard let idx = args.firstIndex(of: flag), idx + 1 < args.count else { return nil }
    return args[idx + 1]
}

let mode = argValue("--mode") ?? "normal"
let oraclePath = argValue("--oracle")
let delayMs = Int(argValue("--delay-ms") ?? "0") ?? 0
let posX = Double(argValue("--x") ?? "200") ?? 200
let posY = Double(argValue("--y") ?? "400") ?? 400

let app = NSApplication.shared
app.setActivationPolicy(.regular)
let controller = FixtureController(mode: mode, oraclePath: oraclePath, delayMs: delayMs, x: posX, y: posY)
_ = controller
app.run()
