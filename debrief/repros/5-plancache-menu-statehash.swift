import Foundation
import AgyCUCore
import ApplicationServices

// 1. serverInstructions byte count & factual accuracy vs validateJavaScript
let inst = MCPServer.serverInstructions
print("serverInstructions.utf8.count = \(inst.utf8.count)")
for expr in [
    "() => { return 1; }",
    "() => 42",
    "const x = 1; x;",
    "Object.prototype",
    "Array.from([1,2])",
    "fetch(\"https://x\")",
    "document.cookie",
    "localStorage.getItem(\"a\")",
    "document.body.innerText"
] {
    let r = ChromeBridge.validateJavaScript(expr)
    switch r {
    case .success:
        print("validateJavaScript(\(expr.debugDescription)) = SUCCESS")
    case .failure(let e):
        print("validateJavaScript(\(expr.debugDescription)) = FAIL(\(e.code.rawValue)): \(e.message)")
    }
}

// 2. PlanCache + include_menus stateHash mismatch reproduction
let cache = PlanCache(filePath: nil)
let baseNode = AXNodeInfo(
    ref: "e1", fingerprint: "AXButton|OK||0.0", pathTag: "0.0",
    role: "AXButton", subrole: nil, title: "OK", descriptionText: "", valueText: "",
    enabled: true, focused: false, isSecret: false,
    frame: CoordinateSpace.globalRect(x: 10, y: 10, width: 60, height: 24), actions: ["AXPress"]
)
let menuNode = AXNodeInfo(
    ref: "e2", fingerprint: "AXMenuBarItem|File||menu.0", pathTag: "menu.0",
    role: "AXMenuBarItem", subrole: nil, title: "File", descriptionText: "", valueText: "",
    enabled: true, focused: false, isSecret: false,
    frame: CoordinateSpace.globalRect(x: 40, y: 0, width: 40, height: 24), actions: ["AXPress"]
)
let snapWithMenus = AXSnapshot(
    epoch: 1, windowId: 100, pid: 999,
    windowFrame: CoordinateSpace.globalRect(x: 0, y: 0, width: 800, height: 600),
    windowTitle: "Untitled", urlHint: nil, nodes: [baseNode, menuNode], elementsByRef: [:], focusRef: nil,
    secretRects: [], secretCount: 0, truncated: false, visitedCount: 2
)
let snapWithoutMenus = AXSnapshot(
    epoch: 2, windowId: 100, pid: 999,
    windowFrame: CoordinateSpace.globalRect(x: 0, y: 0, width: 800, height: 600),
    windowTitle: "Untitled", urlHint: nil, nodes: [baseNode], elementsByRef: [:], focusRef: nil,
    secretRects: [], secretCount: 0, truncated: false, visitedCount: 1
)
let step = CompiledStep(action: "click", target: StepTargetSpec(role: "MenuBarItem", label: "File"))
cache.recordSuccess(bundleId: "com.apple.TextEdit", stateHash: snapWithMenus.stateHash, goal: "open file menu", steps: [step])
let hitWithMenus = cache.lookup(bundleId: "com.apple.TextEdit", stateHash: snapWithMenus.stateHash, goal: "open file menu") != nil
let hitWithoutMenus = cache.lookup(bundleId: "com.apple.TextEdit", stateHash: snapWithoutMenus.stateHash, goal: "open file menu") != nil
print("PlanCache stateHash withMenus=\(snapWithMenus.stateHash.prefix(12)) withoutMenus=\(snapWithoutMenus.stateHash.prefix(12))")
print("PlanCache lookup withMenus=\(hitWithMenus) withoutMenus=\(hitWithoutMenus)")

// 3. ActionRunner.rawStepsTargetMenu & stepTargetsMenu edge cases
print("rawStepsTargetMenu(AXMenu) = \(ActionRunner.rawStepsTargetMenu([["action": "click", "target": ["role": "AXMenu", "label": "File"]]]))")
print("rawStepsTargetMenu(MenuBarItem) = \(ActionRunner.rawStepsTargetMenu([["action": "click", "target": ["role": "MenuBarItem", "label": "File"]]]))")
print("rawStepsTargetMenu(path_hint='menubar_extra') = \(ActionRunner.rawStepsTargetMenu([["action": "click", "target": ["path_hint": "menubar_extra"]]]))")
print("rawStepsTargetMenu(nil) = \(ActionRunner.rawStepsTargetMenu(nil))")
print("rawStepsTargetMenu(expect only) = \(ActionRunner.rawStepsTargetMenu([["action": "click", "ref": "e1", "expect": ["text": "Save"]]]))")

// 4. missingWindowMessage boundary values
print("missingWindowMessage(999_999) = \(AXEngine.missingWindowMessage(windowId: 999_999, bundleId: nil))")
print("missingWindowMessage(1_000_000) = \(AXEngine.missingWindowMessage(windowId: 1_000_000, bundleId: nil))")
print("missingWindowMessage(nil, 'com.google.Chrome') = \(AXEngine.missingWindowMessage(windowId: nil, bundleId: "com.google.Chrome"))")
print("missingWindowMessage(nil, nil) = \(AXEngine.missingWindowMessage(windowId: nil, bundleId: nil))")

// 5. ActionRunner.execute real path check (assert step targeting menu)
let ax = AXEngine()
let policy = SecurityPolicy(config: UserPolicyConfig(allowedBundleIds: ["com.example.App"]))
let audit = AuditLogger(logPath: "/tmp/agy-cu-review-deepseek/audit.jsonl")
let input = InputEngine()
let obs = EventObserver()
let runner = ActionRunner(ax: ax, input: input, policy: policy, audit: audit, eventObserver: obs, planCache: cache)
let sysEl = AXUIElementCreateSystemWide()
let res = try runner.execute(
    rawArgs: ["steps": [["action": "assert", "target": ["role": "AXMenuItem", "label": "Save"], "expect": ["text": "OK"]]]],
    windowId: 100, pid: 999, bundleId: "com.example.App", axWindow: sysEl,
    initialEpoch: 1, initialSnapshot: snapWithoutMenus, imageTransforms: [:],
    epochProvider: { 1 }, epochBumper: { 2 }, background: true, webOnly: false, includeMenus: false
)
print("ActionRunner.execute(assert MenuItem, includeMenus:false) -> include_menus=\(res.payload["include_menus"] ?? "nil") ok=\(res.payload["ok"] ?? "nil")")

// 6. Real MCP initialize response test
let server = MCPServer()
let sema = DispatchSemaphore(value: 0)
Task {
    let initReq = #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2024-11-05","capabilities":{},"clientInfo":{"name":"probe","version":"1"}}}"#
    if let resp = await server.handleJSONLine(initReq),
       let d = resp.data(using: .utf8),
       let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
       let result = obj["result"] as? [String: Any],
       let instructions = result["instructions"] as? String {
        print("MCP initialize instructions bytes=\(instructions.utf8.count) keys=\(result.keys.sorted())")
    }
    sema.signal()
}
sema.wait()
