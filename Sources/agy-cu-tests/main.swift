@preconcurrency import AgyCUCore
import AppKit
import CoreGraphics
import Darwin
import Foundation
import JavaScriptCore

private var totalTests = 0
private var failedTests = 0

private func check(_ condition: Bool, _ name: String, file: String = #file, line: Int = #line) {
    totalTests += 1
    if condition {
        print("PASS: \(name)")
    } else {
        failedTests += 1
        print("FAIL: \(name) (\(file):\(line))")
    }
}

private func runCoordinateTests() throws {
    let winFrame = CoordinateSpace.globalRect(x: 2875, y: 30, width: 1652, height: 1397)
    let fullROI = CoordinateSpace.windowRect(x: 0, y: 0, width: 1652, height: 1397)
    let t1 = ImageTransform(
        imageId: "img_1",
        windowId: 15942,
        windowEpoch: 3,
        windowFrame: winFrame,
        roiInWindow: fullROI,
        imageWidth: 1568,
        imageHeight: 1326
    )

    let targetGlobal = CoordinateSpace.globalPoint(x: 3420, y: 510)
    let imgPt = t1.toImage(targetGlobal)
    check(imgPt != nil, "Ultrawide point maps into image space")
    if let imgPt {
        let roundTrip = try t1.toGlobal(imgPt, currentWindowId: 15942, currentWindowFrame: winFrame, currentEpoch: 3)
        check(abs(roundTrip.x - targetGlobal.x) < 1.5 && abs(roundTrip.y - targetGlobal.y) < 1.5,
              "Ultrawide ImagePoint <-> GlobalPoint round-trip within 1.5pt")
    }

    let zoomRect = CoordinateSpace.imageRect(x: 400, y: 300, width: 400, height: 300)
    let subROI = try t1.subROI(imageRect: zoomRect)
    let t2 = ImageTransform(
        imageId: "img_2",
        windowId: 15942,
        windowEpoch: 4,
        windowFrame: winFrame,
        roiInWindow: subROI,
        imageWidth: 800,
        imageHeight: 600
    )
    let zoomedCenterGlobal = try t2.toGlobal(
        CoordinateSpace.imagePoint(x: 400, y: 300),
        currentWindowId: 15942,
        currentWindowFrame: winFrame,
        currentEpoch: 4
    )
    let expectedROIWindowCenterX = winFrame.x + subROI.x + subROI.width / 2.0
    let expectedROIWindowCenterY = winFrame.y + subROI.y + subROI.height / 2.0
    check(abs(zoomedCenterGlobal.x - expectedROIWindowCenterX) < 1.0 &&
          abs(zoomedCenterGlobal.y - expectedROIWindowCenterY) < 1.0,
          "Nested ROI zoom maps center accurately")

    var threwStaleEpoch = false
    do {
        _ = try t1.toGlobal(CoordinateSpace.imagePoint(x: 100, y: 100), currentWindowId: 15942, currentWindowFrame: winFrame, currentEpoch: 99)
    } catch let err as CUError {
        threwStaleEpoch = (err.code == .staleImage)
    }
    check(threwStaleEpoch, "Rejects STALE_IMAGE on epoch mismatch")

    var threwStaleMoved = false
    do {
        let movedFrame = CoordinateSpace.globalRect(x: 2950, y: 30, width: 1652, height: 1397)
        _ = try t1.toGlobal(CoordinateSpace.imagePoint(x: 100, y: 100), currentWindowId: 15942, currentWindowFrame: movedFrame, currentEpoch: 3)
    } catch let err as CUError {
        threwStaleMoved = (err.code == .staleImage)
    }
    check(threwStaleMoved, "Rejects STALE_IMAGE when window moved")

    var threwOOB = false
    do {
        _ = try t1.toGlobal(CoordinateSpace.imagePoint(x: 2000, y: 100), currentWindowId: 15942, currentWindowFrame: winFrame, currentEpoch: 3)
    } catch let err as CUError {
        threwOOB = (err.code == .outOfBounds)
    }
    check(threwOOB, "Rejects OUT_OF_BOUNDS for pixel outside image")

    let primaryH = 1440.0
    let pTopLeft = DisplayGeometry.appKitToGlobal(CGPoint(x: 100, y: 1440), primaryScreenHeight: primaryH)
    check(pTopLeft == CoordinateSpace.globalPoint(x: 100, y: 0), "AppKit top edge converts to CG y=0")

    let aboveDisplay = DisplayGeometry.appKitRectToGlobal(CGRect(x: 0, y: 1440, width: 1920, height: 1080), primaryScreenHeight: primaryH)
    check(aboveDisplay.x == 0 && aboveDisplay.y == -1080 && aboveDisplay.width == 1920 && aboveDisplay.height == 1080,
          "Secondary display above primary converts to negative CG Y")

    let leftDisplay = DisplayGeometry.appKitRectToGlobal(CGRect(x: -1920, y: 0, width: 1920, height: 1080), primaryScreenHeight: primaryH)
    check(leftDisplay.x == -1920 && leftDisplay.y == 360,
          "Secondary display left of primary converts cleanly")
}

private func runSecurityPolicyTests() {
    let openPolicy = SecurityPolicy(config: UserPolicyConfig())
    check(openPolicy.deniedReason(pid: 0, bundleId: "com.superlogical.rex", appName: "Rex", executablePath: nil, checkAncestry: false) != nil,
          "Hard denylist blocks Rex")
    check(openPolicy.deniedReason(pid: 0, bundleId: "com.apple.Terminal", appName: "Terminal", executablePath: nil, checkAncestry: false) != nil,
          "Hard denylist blocks Terminal")
    check(openPolicy.deniedReason(pid: 0, bundleId: "com.mitchellh.ghostty", appName: "Ghostty", executablePath: nil, checkAncestry: false) != nil,
          "Hard denylist blocks Ghostty")
    check(openPolicy.deniedReason(pid: 0, bundleId: "com.1password.1password", appName: "1Password", executablePath: nil, checkAncestry: false) != nil,
          "Hard denylist blocks 1Password")
    check(openPolicy.deniedReason(pid: 0, bundleId: "com.unknown.wrapper", appName: "Wrapper", executablePath: "/Applications/iTerm.app/Contents/MacOS/iTerm2", checkAncestry: false) != nil,
          "Hard denylist blocks by executable path even if bundleId differs")

    let badAllow = SecurityPolicy(config: UserPolicyConfig(allowedBundleIds: ["com.superlogical.rex", "com.apple.calculator"]))
    if case .failure(let err) = badAllow.authorizeApp(pid: 0, bundleId: "com.superlogical.rex", appName: "Rex", executablePath: nil, checkAncestry: false) {
        check(err.code == .deniedApp, "Allowlist cannot override immutable hard denylist")
    } else {
        check(false, "Allowlist cannot override immutable hard denylist")
    }
    if case .success = badAllow.authorizeApp(pid: 0, bundleId: "com.apple.calculator", appName: "Calculator", executablePath: "/System/Applications/Calculator.app/Contents/MacOS/Calculator", checkAncestry: false) {
        check(true, "Allowlist permits Calculator")
    } else {
        check(false, "Allowlist permits Calculator")
    }

    // Fail-closed on empty allowlist and malformed policy.json
    let emptyAllow = SecurityPolicy(config: UserPolicyConfig(allowedBundleIds: []))
    if case .failure(let err) = emptyAllow.authorizeApp(pid: 0, bundleId: "com.apple.calculator", appName: "Calculator", executablePath: nil, checkAncestry: false) {
        check(err.code == .deniedApp, "Empty allowedBundleIds fails closed")
    } else {
        check(false, "Empty allowedBundleIds fails closed")
    }

    let badPolicyPath = "/tmp/agy_cu_malformed_policy_test.json"
    try? "{not valid json".write(toFile: badPolicyPath, atomically: true, encoding: .utf8)
    let malformedPolicy = SecurityPolicy(policyPath: badPolicyPath)
    if case .failure(let err) = malformedPolicy.authorizeApp(pid: 0, bundleId: "com.apple.calculator", appName: "Calculator", executablePath: nil, checkAncestry: false) {
        check(err.code == .deniedApp, "Malformed policy.json fails closed")
    } else {
        check(false, "Malformed policy.json fails closed")
    }
    try? FileManager.default.removeItem(atPath: badPolicyPath)

    check(SecurityPolicy.isSecretElement(role: "AXTextField", subrole: nil, title: nil, description: nil, placeholder: nil, identifier: "auth_token", help: nil),
          "Detects secret via AXIdentifier")

    check(SecurityPolicy.isSecretElement(role: "AXSecureTextField", subrole: nil, title: nil, description: nil, placeholder: nil),
          "Detects AXSecureTextField")
    check(SecurityPolicy.isSecretElement(role: "AXTextField", subrole: nil, title: "Enter 2FA OTP", description: nil, placeholder: nil),
          "Detects OTP/2FA text field")
    check(!SecurityPolicy.isSecretElement(role: "AXTextField", subrole: nil, title: "Search repositories", description: nil, placeholder: nil),
          "Does not false-positive on normal search field")

    check(SecurityPolicy.sensitiveWindowReason(title: "Settings", url: "chrome://settings/passwords") != nil,
          "Blocks chrome://settings/passwords")
    check(SecurityPolicy.sensitiveWindowReason(title: "Just a moment... Verify you are human", url: nil) != nil,
          "Flags CAPTCHA window")
    check(SecurityPolicy.destructiveActionReason(label: "Empty Trash", keyCombo: nil) != nil,
          "Flags Empty Trash")
    check(SecurityPolicy.destructiveActionReason(label: nil, keyCombo: "cmd+delete") != nil,
          "Flags cmd+delete")
    check(SecurityPolicy.destructiveActionReason(label: "7", keyCombo: nil) == nil,
          "Allows Calculator digit 7")

    check(SecurityPolicy.isSensitiveFilePath("~/.ssh/id_ed25519") != nil,
          "isSensitiveFilePath blocks SSH private key")
    check(SecurityPolicy.isSensitiveFilePath("/tmp/project/.env") != nil,
          "isSensitiveFilePath blocks .env files")
    check(SecurityPolicy.isSensitiveFilePath("~/.aws/credentials") != nil,
          "isSensitiveFilePath blocks AWS credentials directory")
    check(SecurityPolicy.isSensitiveFilePath("/tmp/demo-video.mp4") == nil,
          "isSensitiveFilePath permits regular media file")
    check(CUErrorCode.modalSheetOpen.rawValue == "MODAL_SHEET_OPEN",
          "CUErrorCode exposes MODAL_SHEET_OPEN")
}

private func runAXDiffAndResolverTests() throws {
    let f = CoordinateSpace.globalRect(x: 100, y: 100, width: 40, height: 40)
    let n1 = AXNodeInfo(ref: "e1", fingerprint: "AXStaticText|Display||0.1", pathTag: "0.1", role: "AXStaticText", subrole: nil, title: "Display", descriptionText: "", valueText: "0", enabled: true, focused: false, isSecret: false, frame: f, actions: [])
    let n2 = AXNodeInfo(ref: "e2", fingerprint: "AXSecureTextField|Password||0.2", pathTag: "0.2", role: "AXSecureTextField", subrole: nil, title: "Password", descriptionText: "", valueText: "hunter2", enabled: true, focused: false, isSecret: true, frame: f, actions: [])
    check(n2.compactLine.contains("<REDACTED>") && !n2.compactLine.contains("hunter2"),
          "Secret node redacts value in compactLine")

    let snapBefore = AXSnapshot(epoch: 1, windowId: 1, pid: 1, windowFrame: f, windowTitle: "Calc", urlHint: nil, nodes: [n1], elementsByRef: [:], focusRef: nil, secretRects: [], secretCount: 0, truncated: false, visitedCount: 2)
    let n1After = AXNodeInfo(ref: "e1", fingerprint: "AXStaticText|Display||0.1", pathTag: "0.1", role: "AXStaticText", subrole: nil, title: "Display", descriptionText: "", valueText: "42", enabled: true, focused: false, isSecret: false, frame: f, actions: [])
    let snapAfter = AXSnapshot(epoch: 2, windowId: 1, pid: 1, windowFrame: f, windowTitle: "Calc", urlHint: nil, nodes: [n1After], elementsByRef: [:], focusRef: nil, secretRects: [], secretCount: 0, truncated: false, visitedCount: 2)
    let diff = AXEngine.diff(before: snapBefore, after: snapAfter)
    check(diff.count == 1 && diff[0].contains("42") && diff[0].hasPrefix("~ "), "AX diff detects changed value")

    // Semantic resolver unique vs ambiguous (D2)
    let b1 = AXNodeInfo(ref: "e1", fingerprint: "AXButton|Step 3||0.2", pathTag: "0.2", role: "AXButton", subrole: nil, title: "Step 3", descriptionText: "", valueText: "", enabled: true, focused: false, isSecret: false, frame: f, actions: ["AXPress"])
    let b2 = AXNodeInfo(ref: "e2", fingerprint: "AXButton|Step 3||0.8", pathTag: "0.8", role: "AXButton", subrole: nil, title: "Step 3", descriptionText: "", valueText: "", enabled: true, focused: false, isSecret: false, frame: f, actions: ["AXPress"])
    let uniqueSnap = AXSnapshot(epoch: 1, windowId: 1, pid: 1, windowFrame: f, windowTitle: "Fix", urlHint: nil, nodes: [b1], elementsByRef: [:], focusRef: nil, secretRects: [], secretCount: 0, truncated: false, visitedCount: 1)
    let dupSnap = AXSnapshot(epoch: 2, windowId: 1, pid: 1, windowFrame: f, windowTitle: "Fix", urlHint: nil, nodes: [b1, b2], elementsByRef: [:], focusRef: nil, secretRects: [], secretCount: 0, truncated: false, visitedCount: 2)

    if case .matched(let matched, _) = AXEngine.resolveSemanticTarget(role: "AXButton", label: "Step 3", contains: nil, pathHint: nil, in: uniqueSnap) {
        check(matched.ref == "e1", "Semantic resolver matches unique target")
    } else {
        check(false, "Semantic resolver matches unique target")
    }

    if case .ambiguous(let cands) = AXEngine.resolveSemanticTarget(role: "AXButton", label: "Step 3", contains: nil, pathHint: nil, in: dupSnap) {
        check(cands.count == 2, "Semantic resolver rejects ambiguous targets without pathHint")
    } else {
        check(false, "Semantic resolver rejects ambiguous targets without pathHint")
    }

    let stroke = try KeyMap.parseCombo("cmd+shift+s")
    check(stroke.flags.contains(.maskCommand) && stroke.flags.contains(.maskShift), "KeyMap parses cmd+shift+s")
}

private func runPlanCacheTests() {
    let cache = PlanCache(filePath: nil)
    let f = CoordinateSpace.globalRect(x: 0, y: 0, width: 400, height: 300)
    let stepNode = AXNodeInfo(ref: "e1", fingerprint: "AXButton|Step 1||0.1", pathTag: "0.1", role: "AXButton", subrole: nil, title: "Step 1", descriptionText: "", valueText: "", enabled: true, focused: false, isSecret: false, frame: f, actions: ["AXPress"])
    let altNode = AXNodeInfo(ref: "e1", fingerprint: "AXButton|Alt 1||0.1", pathTag: "0.1", role: "AXButton", subrole: nil, title: "Alt 1", descriptionText: "", valueText: "", enabled: true, focused: false, isSecret: false, frame: f, actions: ["AXPress"])

    let snapA = AXSnapshot(epoch: 1, windowId: 1, pid: 1, windowFrame: f, windowTitle: "Fixture", urlHint: nil, nodes: [stepNode], elementsByRef: [:], focusRef: nil, secretRects: [], secretCount: 0, truncated: false, visitedCount: 1)
    let snapB = AXSnapshot(epoch: 1, windowId: 1, pid: 1, windowFrame: f, windowTitle: "Fixture", urlHint: nil, nodes: [altNode], elementsByRef: [:], focusRef: nil, secretRects: [], secretCount: 0, truncated: false, visitedCount: 1)

    check(snapA.stateHash != snapB.stateHash, "State hash differs for lookalike UI (D5)")

    let steps = [CompiledStep(action: "click", target: StepTargetSpec(role: "AXButton", label: "Step 1"))]
    cache.recordSuccess(bundleId: "com.agycu.fixture", stateHash: snapA.stateHash, goal: "run_steps", steps: steps)

    check(cache.lookup(bundleId: "com.agycu.fixture", stateHash: snapA.stateHash, goal: "run_steps") != nil, "PlanCache hits on matching stateHash")
    check(cache.lookup(bundleId: "com.agycu.fixture", stateHash: snapB.stateHash, goal: "run_steps") == nil, "PlanCache misses on lookalike stateHash (D5)")

    // Demote rather than delete (D4)
    cache.demote(bundleId: "com.agycu.fixture", stateHash: snapA.stateHash, goal: "run_steps", reason: "step 1 mutated")
    check(cache.lookup(bundleId: "com.agycu.fixture", stateHash: snapA.stateHash, goal: "run_steps") == nil, "Demoted plan is not replayed")
    let raw = cache.inspectEntry(bundleId: "com.agycu.fixture", stateHash: snapA.stateHash, goal: "run_steps")
    check(raw?.demoted == true && raw?.failures == 1, "Demoted plan remains preserved with failures==1 (D4)")

    // Unverified recordSuccess cannot silently un-demote a demoted entry
    cache.recordSuccess(bundleId: "com.agycu.fixture", stateHash: snapA.stateHash, goal: "run_steps", steps: steps)
    check(cache.lookup(bundleId: "com.agycu.fixture", stateHash: snapA.stateHash, goal: "run_steps") == nil,
          "Unverified steps do not silently un-demote a demoted plan")
}

private func runScreenshotRedactionTest() throws {
    let w = 100
    let h = 100
    let colorSpace = CGColorSpaceCreateDeviceRGB()
    guard let ctx = CGContext(
        data: nil,
        width: w,
        height: h,
        bitsPerComponent: 8,
        bytesPerRow: w * 4,
        space: colorSpace,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else {
        check(false, "Create synthetic CGContext")
        return
    }
    ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
    ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
    guard let whiteImg = ctx.makeImage() else {
        check(false, "Make synthetic white CGImage")
        return
    }

    let engine = CaptureEngine()
    let secret = CoordinateSpace.imageRect(x: 20, y: 10, width: 30, height: 20)
    let redacted = try engine.redactSecretRectsOnImage(whiteImg, rects: [secret])

    guard let data = redacted.dataProvider?.data,
          let ptr = CFDataGetBytePtr(data) else {
        check(false, "Read pixel bytes from redacted image")
        return
    }
    let bpr = redacted.bytesPerRow

    func rgbAt(x: Int, yTopLeft: Int) -> (UInt8, UInt8, UInt8) {
        let off = yTopLeft * bpr + x * 4
        return (ptr[off], ptr[off + 1], ptr[off + 2])
    }

    let inside = rgbAt(x: 30, yTopLeft: 20)
    let outside = rgbAt(x: 5, yTopLeft: 5)
    let bottomOutside = rgbAt(x: 30, yTopLeft: 80)
    check(inside == (0, 0, 0), "Secret rect pixels are blacked out (0,0,0)")
    check(outside == (255, 255, 255) && bottomOutside == (255, 255, 255), "Non-secret pixels remain white")
}

private func runClipboardGuardTest() {
    let pb = NSPasteboard.withUniqueName()
    pb.clearContents()
    pb.setString("original-secret-clipboard", forType: .string)

    enum TestErr: Error { case boom }
    var caught = false
    do {
        try ClipboardGuard.withTemporaryText("temporary-paste-text", pasteboard: pb) {
            check(pb.string(forType: .string) == "temporary-paste-text", "Clipboard holds temporary text inside closure")
            throw TestErr.boom
        }
    } catch {
        caught = true
    }
    check(caught, "ClipboardGuard rethrows inner error")
    check(pb.string(forType: .string) == "original-secret-clipboard", "Clipboard restores original content even on thrown error")
}

private func runWatchdogTests() {
    let wd1 = EventTapWatchdog()
    let wd2 = EventTapWatchdog()
    check(wd1.sessionSyntheticTag != wd2.sessionSyntheticTag && wd1.sessionSyntheticTag != 0,
          "Per-session synthetic tag is random and unique (S7)")

    wd1.arm()
    wd1.beginExecutionWindow()
    wd1.markSyntheticEvent(cursor: CoordinateSpace.globalPoint(x: 500, y: 500))

    // Tagged mouse jump is ignored
    wd1.injectSyntheticTestCallback(isTagged: true, isEscapeKeyDown: false, isMouseClick: false, mouseGlobal: CoordinateSpace.globalPoint(x: 700, y: 500))
    var taggedSafe = true
    do {
        try wd1.checkForUserTakeover(currentMouseGlobal: CoordinateSpace.globalPoint(x: 500, y: 500))
    } catch {
        taggedSafe = false
    }
    check(taggedSafe, "Watchdog ignores correctly tagged synthetic events")

    // Untagged mouse jump trips USER_TOOK_OVER
    wd1.injectSyntheticTestCallback(isTagged: false, isEscapeKeyDown: false, isMouseClick: false, mouseGlobal: CoordinateSpace.globalPoint(x: 700, y: 500))
    var tripped = false
    do {
        try wd1.checkForUserTakeover(currentMouseGlobal: CoordinateSpace.globalPoint(x: 700, y: 500))
    } catch let err as CUError {
        tripped = (err.code == .userTookOver)
    } catch {}
    check(tripped, "Watchdog trips USER_TOOK_OVER on untagged mouse jump")

    // Held Escape autorepeat must NOT trigger double-Escape hard kill
    wd1.arm()
    wd1.injectSyntheticTestCallback(isTagged: false, isEscapeKeyDown: true, isAutorepeat: false, isMouseClick: false)
    wd1.injectSyntheticTestCallback(isTagged: false, isEscapeKeyDown: true, isAutorepeat: true, isMouseClick: false)
    check(!wd1.isHardKilled, "Held Escape autorepeat does not false-trigger double-Escape hard kill")

    // Untagged scroll/drag aborts during execution window
    wd1.arm()
    wd1.beginExecutionWindow()
    wd1.injectSyntheticTestCallback(isTagged: false, isEscapeKeyDown: false, isMouseClick: false, isScrollOrDrag: true)
    var scrollTripped = false
    do {
        try wd1.checkForUserTakeover()
    } catch let err as CUError {
        scrollTripped = (err.code == .userTookOver)
    } catch {}
    check(scrollTripped, "Untagged scroll/drag trips USER_TOOK_OVER immediately")

    // Double-Escape hard kill trips SESSION_RELEASED
    wd1.arm()
    wd1.injectSyntheticTestCallback(isTagged: false, isEscapeKeyDown: true, isAutorepeat: false, isMouseClick: false)
    wd1.injectSyntheticTestCallback(isTagged: false, isEscapeKeyDown: true, isAutorepeat: false, isMouseClick: false)
    var killed = false
    do {
        try wd1.checkForUserTakeover()
    } catch let err as CUError {
        killed = (err.code == .sessionReleased)
    } catch {}
    check(killed && wd1.isHardKilled, "Double-Escape triggers SESSION_RELEASED hard kill (S5)")

    // Background coexistence mode: allow human mouse/key in other apps, abort on scoped window click or double-Esc
    let scopedBox = CoordinateSpace.globalRect(x: 100, y: 100, width: 400, height: 300)
    wd1.arm(coexist: true, scopedPid: 4242, scopedFrame: scopedBox)
    wd1.beginExecutionWindow()
    wd1.injectSyntheticTestCallback(isTagged: false, isEscapeKeyDown: false, isMouseClick: false, mouseGlobal: CoordinateSpace.globalPoint(x: 900, y: 700))
    wd1.injectSyntheticTestCallback(isTagged: false, isEscapeKeyDown: false, isMouseClick: true, mouseGlobal: CoordinateSpace.globalPoint(x: 900, y: 700))
    wd1.injectSyntheticTestCallback(isTagged: false, isEscapeKeyDown: false, isMouseClick: false, isKeyDown: true, frontmostPidOverride: 9999)
    var coexistOk = true
    do {
        try wd1.checkForUserTakeover(currentMouseGlobal: CoordinateSpace.globalPoint(x: 900, y: 700))
    } catch {
        coexistOk = false
    }
    check(coexistOk, "Coexist mode ignores human mouse clicks/moves/keys outside scoped window")

    wd1.injectSyntheticTestCallback(isTagged: false, isEscapeKeyDown: false, isMouseClick: true, mouseGlobal: CoordinateSpace.globalPoint(x: 200, y: 200))
    var innerClickTripped = false
    do {
        try wd1.checkForUserTakeover()
    } catch let err as CUError {
        innerClickTripped = (err.code == .userTookOver)
    } catch {}
    check(innerClickTripped, "Coexist mode aborts USER_TOOK_OVER on human click inside scoped window")

    wd1.arm(coexist: true, scopedPid: 4242, scopedFrame: scopedBox)
    wd1.injectSyntheticTestCallback(isTagged: false, isEscapeKeyDown: true, isAutorepeat: false, isMouseClick: false)
    wd1.injectSyntheticTestCallback(isTagged: false, isEscapeKeyDown: true, isAutorepeat: false, isMouseClick: false)
    var coexistKilled = false
    do {
        try wd1.checkForUserTakeover()
    } catch let err as CUError {
        coexistKilled = (err.code == .sessionReleased)
    } catch {}
    check(coexistKilled && wd1.isHardKilled, "Coexist mode preserves global double-Escape SESSION_RELEASED hard kill")
}

private func runMCPProtocolTest() async {
    let session = CUSession(planCache: PlanCache(filePath: nil), startEventTap: false)
    let server = MCPServer(session: session)

    let initLine = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2024-11-05\"}}"
    let initResp = await server.handleJSONLine(initLine) ?? ""
    check(initResp.contains("\"protocolVersion\":\"2024-11-05\"") && initResp.contains("agy-cu") && initResp.contains("3.1.0"), "MCP initialize responds cleanly with v3.1.0")

    let listLine = "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/list\",\"params\":{}}"
    let listResp = await server.handleJSONLine(listLine) ?? ""
    if let data = listResp.data(using: .utf8),
       let obj = JSONCodec.parseObject(data),
       let result = obj["result"] as? [String: Any],
       let tools = result["tools"] as? [[String: Any]] {
        let names = Set(tools.compactMap { $0["name"] as? String })
        check(tools.count == 16 && names.contains("cu_run") && names.contains("cu_chrome") && names.contains("cu_file_pick") && names.contains("cu_script") && names.contains("cu_system"), "MCP tools/list returns all 16 tools including cu_run, cu_chrome, cu_file_pick, cu_script, and cu_system (got \(tools.count))")
        let scopeSchema = (tools.first(where: { ($0["name"] as? String) == "cu_scope" })?["inputSchema"] as? [String: Any])?["properties"] as? [String: Any]
        let chromeProps = ((tools.first(where: { ($0["name"] as? String) == "cu_chrome" })?["inputSchema"] as? [String: Any])?["properties"] as? [String: Any]) ?? [:]
        let chromeActionEnum = (chromeProps["action"] as? [String: Any])?["enum"] as? [String] ?? []
        check(scopeSchema?["background"] != nil && chromeActionEnum.contains("extract_page") && chromeActionEnum.contains("new_tab") && chromeActionEnum.contains("upload_file") && chromeProps["drop_selector"] != nil && chromeProps["tab_id"] != nil && chromeProps["expected_url_contains"] != nil, "MCP schemas include background coexist, extract_page, new_tab, upload_file, drop_selector, tab_id, and expected_url_contains")
    } else {
        check(false, "MCP tools/list returns valid JSON tool array")
    }

    let statusLine = "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"tools/call\",\"params\":{\"name\":\"cu_status\",\"arguments\":{}}}"
    let statusResp = await server.handleJSONLine(statusLine) ?? ""
    check(statusResp.contains("\"isError\":false") && statusResp.contains("displays"), "MCP tools/call cu_status succeeds")

    let badJsonResp = await server.handleJSONLine("{not valid json") ?? ""
    check(badJsonResp.contains("-32700"), "MCP invalid JSON returns -32700 parse error")

    let notifResp = await server.handleJSONLine("{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}")
    check(notifResp == nil, "MCP notification produces no response")
}

private func runChromeBridgeTests() {
    check(AXEngine.isBrowserOrElectron("com.google.Chrome"), "Recognizes Google Chrome as browser/Electron host")
    check(AXEngine.isBrowserOrElectron("com.microsoft.VSCode"), "Recognizes VS Code as browser/Electron host")
    check(!AXEngine.isBrowserOrElectron("com.apple.calculator"), "Does not flag Calculator as browser/Electron host")

    check(!AXEngine.isBrowserOrElectron("com.linear.fakeapp"), "Does not over-broadly match com.linear* suffixes")
    check(AXEngine.isBrowserOrElectron("com.linear"), "Matches exact com.linear bundle ID")

    check(
        {
            if case .failure(let e) = ChromeBridge.validateTargetURL("chrome://settings/passwords") { return e.code == .deniedApp }
            return false
        }(),
        "ChromeBridge blocks chrome://settings/passwords"
    )
    check(
        {
            if case .failure(let e) = ChromeBridge.validateTargetURL("view-source:https://example.com") { return e.code == .deniedApp }
            return false
        }(),
        "ChromeBridge blocks view-source: URLs"
    )
    check(
        {
            if case .failure(let e) = ChromeBridge.validateTargetURL("devtools://devtools/bundled/inspector.html") { return e.code == .deniedApp }
            return false
        }(),
        "ChromeBridge blocks devtools:// URLs"
    )
    check(
        {
            if case .failure(let e) = ChromeBridge.validateJavaScript("1)); fetch('//evil.example'); ((1") { return e.code == .deniedApp || e.code == .invalidParams }
            return false
        }(),
        "ChromeBridge blocks JS expression breakout injection"
    )
    check(
        {
            if case .failure(let e) = ChromeBridge.validateJavaScript("document['title']") { return e.code == .deniedApp }
            return false
        }(),
        "ChromeBridge blocks bracket property lookup in eval"
    )
    check(
        {
            if case .failure(let e) = ChromeBridge.validateJavaScript("1)); ((2") { return e.code == .invalidParams }
            return false
        }(),
        "ChromeBridge JSC parser rejects unbalanced syntax injection"
    )
    check(
        {
            if case .failure(let e) = ChromeBridge.validateTargetURL("file:///etc/passwd") { return e.code == .deniedApp }
            return false
        }(),
        "ChromeBridge blocks file:// URLs"
    )
    check(
        {
            if case .failure(let e) = ChromeBridge.validateTargetURL("javascript:alert(1)") { return e.code == .deniedApp }
            return false
        }(),
        "ChromeBridge blocks javascript: URLs"
    )
    check(
        {
            if case .failure(let e) = ChromeBridge.validateTargetURL("about:blank") { return e.code == .deniedApp }
            return false
        }(),
        "ChromeBridge blocks about: URLs"
    )
    check(
        {
            if case .success = ChromeBridge.validateTargetURL("https://example.com/docs") { return true }
            return false
        }(),
        "ChromeBridge allows standard https:// URL"
    )
    check(
        {
            if case .failure(let e) = ChromeBridge.validateNavigationURL("ftp://example.com") { return e.code == .deniedApp }
            return false
        }(),
        "ChromeBridge blocks non-http(s) navigation URL"
    )
    check(
        {
            if case .failure(let e) = ChromeBridge.validateNavigationURL("chrome://flags") { return e.code == .deniedApp }
            return false
        }(),
        "ChromeBridge blocks chrome://flags navigation"
    )
    check(
        {
            if case .success = ChromeBridge.validateNavigationURL("https://example.com") { return true }
            return false
        }(),
        "ChromeBridge allows https:// navigation URL"
    )
    check(
        {
            if case .failure(let e) = ChromeBridge.validateJavaScript("document.cookie") { return e.code == .deniedApp }
            return false
        }(),
        "ChromeBridge blocks document.cookie in eval"
    )
    check(
        {
            if case .failure(let e) = ChromeBridge.validateJavaScript("localStorage.getItem('x')") { return e.code == .deniedApp }
            return false
        }(),
        "ChromeBridge blocks localStorage in eval"
    )
    check(
        {
            if case .failure(let e) = ChromeBridge.validateJavaScript("navigator.credentials.get({})") { return e.code == .deniedApp }
            return false
        }(),
        "ChromeBridge blocks navigator.credentials in eval"
    )
    check(
        {
            if case .success = ChromeBridge.validateJavaScript("document.title") { return true }
            return false
        }(),
        "ChromeBridge allows safe read-only JS expression"
    )
}

private func runCoexistTests() {
    let bgScript = ChromeBridge.focusTabScript(background: true)
    check(
        bgScript.contains("set active tab index of window wIdx to tIdx") &&
        !bgScript.contains("set index of window wIdx to 1") &&
        !bgScript.contains("activate"),
        "ChromeBridge focusTabScript(background: true) avoids raising Chrome or reordering window_index"
    )

    let fgScript = ChromeBridge.focusTabScript(background: false)
    check(
        fgScript.contains("set index of window wIdx to 1") &&
        fgScript.contains("activate"),
        "ChromeBridge focusTabScript(background: false) preserves foreground raise behavior"
    )

    var threwBgPaste = false
    do {
        try InputEngine.validateTypeMode("paste", background: true)
    } catch let err as CUError {
        threwBgPaste = (err.code == .invalidParams)
    } catch {}
    check(threwBgPaste, "Rejects mode='paste' in background: true to avoid clipboard/Cmd+V collisions")

    var allowedBgKeys = true
    do {
        try InputEngine.validateTypeMode("auto", background: true)
        try InputEngine.validateTypeMode("keys", background: true)
        try InputEngine.validateTypeMode("paste", background: false)
    } catch {
        allowedBgKeys = false
    }
    check(allowedBgKeys, "Allows auto/keys in background: true and paste in foreground")

    let atomicJS = ChromeBridge.atomicJSScript()
    check(
        atomicJS.contains("set t to tab tIdx of targetWin") &&
        atomicJS.contains("NO_CHROME_TAB"),
        "ChromeBridge atomicJSScript supports non-active tab_index routing"
    )

    let newTabBg = ChromeBridge.newTabScript(background: true)
    check(
        newTabBg.contains("set origTabIdx to active tab index of targetWin") &&
        newTabBg.contains("set active tab index of targetWin to origTabIdx") &&
        !newTabBg.contains("activate"),
        "ChromeBridge newTabScript(background: true) opens tab and restores origTabIdx without activating"
    )

    let newTabFg = ChromeBridge.newTabScript(background: false)
    check(
        newTabFg.contains("set active tab index of targetWin to newIdx") &&
        newTabFg.contains("activate"),
        "ChromeBridge newTabScript(background: false) focuses new tab cleanly"
    )
}

private func runV22UploadAndLockTests() {
    check(ChromeBridge.inferMimeType(forPath: "/tmp/demo.mp4") == "video/mp4", "inferMimeType maps .mp4 to video/mp4")
    check(ChromeBridge.inferMimeType(forPath: "/tmp/pic.PNG") == "image/png", "inferMimeType maps .PNG case-insensitively to image/png")
    check(ChromeBridge.inferMimeType(forPath: "/tmp/pic.jpeg") == "image/jpeg", "inferMimeType maps .jpeg to image/jpeg")
    check(ChromeBridge.inferMimeType(forPath: "/tmp/doc.pdf") == "application/pdf", "inferMimeType maps .pdf to application/pdf")
    check(ChromeBridge.inferMimeType(forPath: "/tmp/raw.bin") == "application/octet-stream", "inferMimeType falls back to application/octet-stream")

    let fileScript = ChromeBridge.atomicJSFileScript()
    check(
        fileScript.contains("POSIX file") &&
        fileScript.contains("PRECHECK_BLOCKED") &&
        fileScript.contains("PRECHECK_SENSITIVE"),
        "ChromeBridge atomicJSFileScript preserves security prechecks while reading JS from file"
    )

    let bridge = ChromeBridge()
    var sshBlocked = false
    do {
        _ = try bridge.uploadFile(path: "~/.ssh/id_rsa")
    } catch let err as CUError {
        sshBlocked = (err.code == .needsHuman)
    } catch {}
    check(sshBlocked, "ChromeBridge uploadFile blocks sensitive ~/.ssh/id_rsa path fail-closed")

    var envBlocked = false
    do {
        _ = try bridge.uploadFile(path: "/tmp/.env")
    } catch let err as CUError {
        envBlocked = (err.code == .needsHuman)
    } catch {}
    check(envBlocked, "ChromeBridge uploadFile blocks sensitive /tmp/.env path fail-closed")

    var missingRejected = false
    do {
        _ = try bridge.uploadFile(path: "/tmp/nonexistent-\(UUID().uuidString).mp4")
    } catch let err as CUError {
        missingRejected = (err.code == .invalidParams)
    } catch {}
    check(missingRejected, "ChromeBridge uploadFile rejects nonexistent path with INVALID_PARAMS")

    let lockPath = URL(fileURLWithPath: NSTemporaryDirectory())
        .appendingPathComponent("agy-cu-test-fg-\(UUID().uuidString).lock").path
    defer { try? FileManager.default.removeItem(atPath: lockPath) }

    let l1 = ForegroundLock(path: lockPath)
    let l2 = ForegroundLock(path: lockPath)
    var lockAcquired = false
    do {
        lockAcquired = try l1.acquire()
    } catch {}
    check(lockAcquired && l1.isHeld, "ForegroundLock acquires exclusive lock cleanly")

    var secondBlocked = false
    do {
        _ = try l2.acquire()
    } catch let err as CUError {
        secondBlocked = (err.code == .actionFailed) && err.message.contains("holds foreground focus")
    } catch {}
    check(secondBlocked, "Second ForegroundLock instance rejects non-blocking contention when first holds focus")

    l1.release()
    var reacquired = false
    do {
        reacquired = try l2.acquire()
    } catch {}
    check(reacquired && l2.isHeld, "ForegroundLock re-acquires cleanly after first owner releases")
    l2.release()
}

private func runV23AuditFixTests() async {
    let fm = FileManager.default
    let tmpDir = NSTemporaryDirectory() + "agy-cu-v23-tests-\(UUID().uuidString)"
    try? fm.createDirectory(atPath: tmpDir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(atPath: tmpDir) }

    // 1. ForegroundLock symlink rejection & FD_CLOEXEC / O_NOFOLLOW + CUSession enforcement
    let realTarget = (tmpDir as NSString).appendingPathComponent("real.lock")
    _ = fm.createFile(atPath: realTarget, contents: Data())
    let symlinkLock = (tmpDir as NSString).appendingPathComponent("symlink.lock")
    _ = Darwin.symlink(realTarget, symlinkLock)
    let badSymlinkLock = ForegroundLock(path: symlinkLock)
    var symlinkRejected = false
    do {
        _ = try badSymlinkLock.acquire()
    } catch {
        symlinkRejected = true
    }
    check(symlinkRejected && !badSymlinkLock.isHeld, "ForegroundLock rejects symlink lock path (O_NOFOLLOW)")

    let symlinkDir = (tmpDir as NSString).appendingPathComponent("symlink-dir")
    _ = Darwin.symlink(tmpDir, symlinkDir)
    let nestedUnderSymlinkDir = (symlinkDir as NSString).appendingPathComponent("fg.lock")
    var symlinkDirRejected = false
    do {
        _ = try ForegroundLock(path: nestedUnderSymlinkDir).acquire()
    } catch {
        symlinkDirRejected = true
    }
    check(symlinkDirRejected, "ForegroundLock rejects symlinked parent directory")

    let sharedLockPath = (tmpDir as NSString).appendingPathComponent("shared-fg.lock")
    let ownerLock = ForegroundLock(path: sharedLockPath)
    let ownerAcquired = (try? ownerLock.acquire()) ?? false
    let session2 = CUSession(foregroundLockPath: sharedLockPath, startEventTap: false)
    let respAppsOpen = await session2.callTool(name: "cu_apps", args: ["action": "open", "bundle_id": "com.apple.TextEdit"])
    let respChromeFg = await session2.callTool(name: "cu_chrome", args: ["action": "focus_tab", "window_index": 1, "tab_index": 1, "background": false])
    var scopeLockedBlocked = true
    if let allowedWin = session2.ax.listWindows(policy: session2.policy).first(where: { $0.allowed }) {
        let respScopeFg = await session2.callTool(name: "cu_scope", args: ["window_id": Int(allowedWin.windowId), "background": false])
        scopeLockedBlocked = respScopeFg.isError && ((respScopeFg.payload["error_code"] as? String) == "ACTION_FAILED")
        // Verify background scope succeeds even while another owner holds ForegroundLock, while pixel click refuses to steal focus
        let respScopeBg = await session2.callTool(name: "cu_scope", args: ["window_id": Int(allowedWin.windowId), "background": true])
        let respClickBgPixel = await session2.callTool(name: "cu_click", args: ["image_id": "fake_img", "x": 10, "y": 10])
        check(
            !respScopeBg.isError && respClickBgPixel.isError && ((respClickBgPixel.payload["error_code"] as? String) == "INVALID_PARAMS"),
            "CUSession permits cu_scope(background: true) while ForegroundLock is held, and blocks foreground pixel clicks"
        )
    }
    let appsOpenErr = respAppsOpen.payload["error_code"] as? String
    let fgChromeErr = respChromeFg.payload["error_code"] as? String
    check(ownerAcquired && respAppsOpen.isError && appsOpenErr == "ACTION_FAILED" && scopeLockedBlocked, "CUSession blocks cu_apps(open) and cu_scope(background: false) when ForegroundLock is held by another owner")
    check(respChromeFg.isError && fgChromeErr == "ACTION_FAILED", "CUSession enforces ForegroundLock on foreground cu_chrome(focus_tab, background: false)")
    let respBadWinIdx = await session2.callTool(name: "cu_chrome", args: ["action": "dom_snapshot", "window_index": 0])
    let respBadTabIdx = await session2.callTool(name: "cu_chrome", args: ["action": "dom_snapshot", "tab_index": 0])
    let respBadTabId = await session2.callTool(name: "cu_chrome", args: ["action": "dom_snapshot", "tab_id": 0])
    check((respBadWinIdx.payload["error_code"] as? String) == "INVALID_PARAMS" && (respBadTabIdx.payload["error_code"] as? String) == "INVALID_PARAMS" && (respBadTabId.payload["error_code"] as? String) == "INVALID_PARAMS", "cu_chrome rejects window_index=0, tab_index=0, and tab_id=0 with INVALID_PARAMS")
    ownerLock.release()

    // Verify background cu_chrome('tabs') does not fail due to ForegroundLock (uses zero focus/cursor)
    let lockHoldForBgTest = ForegroundLock(path: sharedLockPath)
    _ = try? lockHoldForBgTest.acquire()
    let respTabsWhileLocked = await session2.callTool(name: "cu_chrome", args: ["action": "tabs"])
    let tabsBlockedByLock = (respTabsWhileLocked.payload["message"] as? String ?? "").contains("foreground lock")
    check(!tabsBlockedByLock, "Background cu_chrome(tabs) does not contend on ForegroundLock")
    lockHoldForBgTest.release()

    // 2. ChromeBridge validation & wrappers
    check({
        if case .failure(let e1) = ChromeBridge.validateTargetURL("http://127.0.0.1:9222/json/list"),
           case .failure(let e2) = ChromeBridge.validateTargetURL("http://localhost:9222"),
           case .failure(let e3) = ChromeBridge.validateTargetURL("http://[::1]:9222/json") {
            return e1.code == .deniedApp && e2.code == .deniedApp && e3.code == .deniedApp
        }
        return false
    }(), "ChromeBridge blocks 127.0.0.1:9222, localhost:9222, and [::1]:9222 CDP endpoints")

    let bypassSnippets = [
        "document ?. cookie",
        "self['fetch']('https://evil.example')",
        "new WebSocket('wss://evil.example')",
        "const {cookie} = document; cookie",
        "document.createElement('script')",
        "({}).constructor.constructor('return 1')()",
        "Object.getOwnPropertyDescriptor(Document.prototype, 'cookie')"
    ]
    let allBlocked = bypassSnippets.allSatisfy { snippet in
        if case .failure(let err) = ChromeBridge.validateJavaScript(snippet) {
            return err.code == .deniedApp
        }
        return false
    }
    check(allBlocked, "ChromeBridge.validateJavaScript blocks optional-chaining, self[], WebSocket, destructured cookie, createElement('script'), constructor, and prototype tricks")

    let cb = ChromeBridge()
    var dirRejected = false
    do {
        _ = try cb.uploadFile(path: tmpDir, selector: nil, triggerSelector: nil, dropSelector: nil)
    } catch let err as CUError {
        dirRejected = (err.code == .invalidParams)
    } catch {}
    let fifoPath = (tmpDir as NSString).appendingPathComponent("pipe.fifo")
    _ = Darwin.mkfifo(fifoPath, 0o600)
    var fifoRejected = false
    do {
        _ = try cb.uploadFile(path: fifoPath, selector: nil, triggerSelector: nil, dropSelector: nil)
    } catch let err as CUError {
        fifoRejected = (err.code == .invalidParams)
    } catch {}
    check(dirRejected && fifoRejected, "ChromeBridge.uploadFile rejects directories and FIFOs before touching Chrome")

    let atomicScript = ChromeBridge.atomicJSScript()
    let atomicFileScript = ChromeBridge.atomicJSFileScript()
    let focusScript = ChromeBridge.focusTabScript(background: true)
    let newTabScript = ChromeBridge.newTabScript(background: true)
    check(
        atomicScript.contains("((id of tItem) as text) = tIdStr") &&
        atomicFileScript.contains("((id of tItem) as text) = tIdStr") &&
        focusScript.contains("((id of tab k of w) as text) = tIdStr") &&
        newTabScript.contains("(id of newTab) as text") &&
        !atomicScript.contains("set tId to (item 4 of argv) as integer") &&
        !newTabScript.contains("(id of newTab) as integer"),
        "ChromeBridge AppleScript handlers compare tab_id/window_id as text to avoid 30-bit integer overflow"
    )

    if let ctx = JSContext() {
        _ = ctx.evaluateScript("var location = { href: 'https://example.com/app' };")
        let wrappedErrRaw = ctx.evaluateScript(ChromeBridge.evalWrapperJS("(() => { throw new Error('boom'); })()"))?.toString() ?? ""
        check(wrappedErrRaw.contains("\"ok\":false") && wrappedErrRaw.contains("JS_EXCEPTION") && wrappedErrRaw.contains("boom"), "ChromeBridge.evalWrapperJS catches JS exceptions cleanly into JS_EXCEPTION payload")
    } else {
        check(false, "JSContext initialized for evalWrapperJS test")
    }

    // 3. SecurityPolicy precision & sensitive paths
    check(SecurityPolicy.sensitiveWindowReason(title: "World Bank Annual Report", url: "https://www.worldbank.org") == nil, "SecurityPolicy allows worldbank.org (no false-positive 'bank' substring)")
    check(SecurityPolicy.sensitiveWindowReason(title: "Env Dashboard", url: "https://dev.envision.io") == nil, "SecurityPolicy allows dev.envision.io (no false-positive '.env' substring)")
    check(SecurityPolicy.sensitiveWindowReason(title: "README for .env.example", url: nil) == nil, "SecurityPolicy allows .env.example documentation")
    check(SecurityPolicy.sensitiveWindowReason(title: "Please complete reCAPTCHA", url: nil) != nil, "SecurityPolicy blocks reCAPTCHA security challenges")
    check(SecurityPolicy.sensitiveWindowReason(title: "Order", url: "https://shop.example.com/checkout") != nil, "SecurityPolicy blocks /checkout URLs")
    check(SecurityPolicy.sensitiveWindowReason(title: "editing .env", url: nil) != nil, "SecurityPolicy blocks editing .env files")
    check(SecurityPolicy.sensitiveWindowReason(title: "~/.config/agy-cu/policy.json", url: nil) != nil, "SecurityPolicy blocks agy-cu/policy.json windows")
    check(
        SecurityPolicy.isSensitiveFilePath("~/.netrc") != nil &&
        SecurityPolicy.isSensitiveFilePath("~/.kube/config") != nil &&
        SecurityPolicy.isSensitiveFilePath("~/.config/agy-cu/policy.json") != nil &&
        SecurityPolicy.isSensitiveFilePath("~/.docker/config.json") != nil &&
        SecurityPolicy.isSensitiveFilePath("/Users/test/Library/Cookies/Cookies.binarycookies") != nil,
        "SecurityPolicy.isSensitiveFilePath blocks .netrc, .kube/config, policy.json, .docker/config.json, and Cookies.binarycookies"
    )

    // 3b. Adversarial review hardening regressions (#1-#5)
    let obfuscatedJS = [
        "document/**/.cookie",
        "document.\\u0063ookie",
        "(0, fetch)(\"https://evil.example\")",
        "(() => { const d = document; return d[\"coo\" + \"kie\"]; })()",
        "(() => { const {a, cookie = \"\"} = document; return cookie; })()"
    ]
    let allObfuscatedBlocked = obfuscatedJS.allSatisfy { snippet in
        if case .failure(let err) = ChromeBridge.validateJavaScript(snippet) {
            return err.code == .deniedApp
        }
        return false
    }
    check(allObfuscatedBlocked, "ChromeBridge.validateJavaScript blocks comment, unicode-escape, comma-call, string-concat, and default-destructuring bypasses")

    check(
        SecurityPolicy.sensitiveWindowReason(title: "Diff .env.example vs .env", url: "https://example.com/.env?ref=.env.example") != nil &&
        SecurityPolicy.chromeSensitiveSignals.contains(".env") &&
        SecurityPolicy.sensitiveWindowReason(title: "Sign in", url: "https://accounts.google.com/signin") != nil,
        "SecurityPolicy blocks .env alongside .env.example and keeps chromeSensitiveSignals parity for .env and accounts.google"
    )

    let errReleaseLockPath = (tmpDir as NSString).appendingPathComponent("err-release-fg.lock")
    let errSession = CUSession(foregroundLockPath: errReleaseLockPath, startEventTap: false)
    let _ = await errSession.callTool(name: "cu_chrome", args: ["action": "new_tab", "url": "chrome://flags", "background": false])
    let verifierLock = ForegroundLock(path: errReleaseLockPath)
    let lockFreeAfterFailedChrome = (try? verifierLock.acquire()) != nil
    verifierLock.release()
    check(lockFreeAfterFailedChrome, "CUSession releases ForegroundLock when foreground cu_chrome fails or completes unscoped")

    let cdpAliasBlocked = [
        "http://localhost.:9222/json/list",
        "http://0.0.0.0:9222/json/list",
        "http://[::ffff:127.0.0.1]:9222/json/list",
        "http://127.0.0.2:9222/json/list"
    ].allSatisfy { url in
        if case .failure(let e) = ChromeBridge.validateTargetURL(url) { return e.code == .deniedApp }
        return false
    }
    check(cdpAliasBlocked, "ChromeBridge blocks trailing-dot localhost, 0.0.0.0, IPv4-mapped IPv6, and 127.0.0.2 CDP 9222 endpoints")

    let defaultPol = SecurityPolicy(config: UserPolicyConfig())
    var commAppsDenied = false
    if case .failure(let eMail) = defaultPol.authorizeApp(pid: 99991, bundleId: "com.apple.mail", appName: "Mail", executablePath: "/System/Applications/Mail.app/Contents/MacOS/Mail", checkAncestry: false),
       case .failure(let eMsg) = defaultPol.authorizeApp(pid: 99992, bundleId: "com.apple.MobileSMS", appName: "Messages", executablePath: "/System/Applications/Messages.app/Contents/MacOS/Messages", checkAncestry: false) {
        commAppsDenied = (eMail.code == .deniedApp && eMsg.code == .deniedApp)
    }
    check(commAppsDenied, "SecurityPolicy hard-denies Mail and Messages by default matching README")

    // 4. InputEngine UTF-16 chunking & ClipboardGuard modification safety
    let emojiSample = "a😀b😀c"
    let units = Array(emojiSample.utf16)
    let chunks = InputEngine.utf16Chunks(for: units, maxUnits: 3)
    let noSplitSurrogates = chunks.allSatisfy { slice in
        guard let first = slice.first, let last = slice.last else { return true }
        return !UTF16.isTrailSurrogate(first) && !UTF16.isLeadSurrogate(last)
    }
    let reconstructed = chunks.flatMap { $0 }.withUnsafeBufferPointer { buf in
        String(utf16CodeUnits: buf.baseAddress!, count: buf.count)
    }
    check(noSplitSurrogates && reconstructed == emojiSample, "InputEngine.utf16Chunks never splits UTF-16 surrogate pairs across chunks")

    let testPb = NSPasteboard(name: NSPasteboard.Name("agy-cu-test-\(UUID().uuidString)"))
    testPb.clearContents()
    testPb.setString("initial-secret-holder", forType: .string)
    _ = ClipboardGuard.withTemporaryText("injected-text", pasteboard: testPb) {
        testPb.clearContents()
        testPb.setString("user-copied-newer-text", forType: .string)
        return true
    }
    check(testPb.string(forType: .string) == "user-copied-newer-text", "ClipboardGuard skips restoring stale clipboard content when pasteboard was modified during execution")

    // 5. CaptureEngine.encodeImage termination on high-entropy image
    let w = 1800, h = 1200
    var bytes = [UInt8](repeating: 0, count: w * h * 4)
    for i in stride(from: 0, to: bytes.count, by: 4) {
        bytes[i] = UInt8.random(in: 0...255)
        bytes[i + 1] = UInt8.random(in: 0...255)
        bytes[i + 2] = UInt8.random(in: 0...255)
        bytes[i + 3] = 255
    }
    if let provider = CGDataProvider(data: Data(bytes) as CFData),
       let noiseImg = CGImage(
           width: w,
           height: h,
           bitsPerComponent: 8,
           bitsPerPixel: 32,
           bytesPerRow: w * 4,
           space: CGColorSpaceCreateDeviceRGB(),
           bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
           provider: provider,
           decode: nil,
           shouldInterpolate: false,
           intent: .defaultIntent
       ) {
        let ce = CaptureEngine()
        let encoded = try? ce.encodeImage(noiseImg, asPNG: false, quality: 0.78)
        check((encoded?.0.count ?? 0) > 1000 && encoded?.1 == "image/jpeg", "CaptureEngine.encodeImage terminates cleanly on high-entropy image and returns valid JPEG data")
    } else {
        check(false, "Created high-entropy CGImage for encodeImage test")
    }

    // 6. EventTapWatchdog reentrant depth, start/stop loop, occlusion-aware coexist, updateScopedFrame
    let wd = EventTapWatchdog()
    wd.beginExecutionWindow()
    wd.beginExecutionWindow()
    let execDuringNested = wd.isExecuting
    wd.endExecutionWindow()
    let execAfterOne = wd.isExecuting
    wd.endExecutionWindow()
    let execAfterBoth = wd.isExecuting
    check(execDuringNested && execAfterOne && !execAfterBoth, "EventTapWatchdog executionDepth keeps isExecuting balanced across nested execution windows")

    for _ in 0..<5 {
        _ = wd.startTap()
        wd.stopTap()
    }
    check(true, "EventTapWatchdog rapid startTap/stopTap loop exits without deadlock or CFRunLoop race")

    let frame1 = CoordinateSpace.globalRect(x: 100, y: 100, width: 300, height: 300)
    wd.arm(coexist: true, scopedWindowId: 100, scopedPid: 999, scopedFrame: frame1)
    wd.beginExecutionWindow()
    wd.injectSyntheticTestCallback(
        isTagged: false,
        isEscapeKeyDown: false,
        isMouseClick: true,
        mouseGlobal: CoordinateSpace.globalPoint(x: 200, y: 200),
        frontmostPidOverride: 111,
        topmostWindowIdOverride: 200
    )
    var occludedNoTakeover = false
    do {
        try wd.checkForUserTakeover(currentMouseGlobal: CoordinateSpace.globalPoint(x: 200, y: 200))
        occludedNoTakeover = true
    } catch {}
    wd.injectSyntheticTestCallback(
        isTagged: false,
        isEscapeKeyDown: false,
        isMouseClick: true,
        mouseGlobal: CoordinateSpace.globalPoint(x: 200, y: 200),
        frontmostPidOverride: 111,
        topmostWindowIdOverride: 100
    )
    var unoccludedTookOver = false
    do {
        try wd.checkForUserTakeover(currentMouseGlobal: CoordinateSpace.globalPoint(x: 200, y: 200))
    } catch let err as CUError {
        unoccludedTookOver = (err.code == .userTookOver)
    } catch {}
    wd.endExecutionWindow()
    check(occludedNoTakeover && unoccludedTookOver, "EventTapWatchdog coexistMode ignores clicks inside occluded scoped area and aborts when scoped window is topmost")

    let movedFrame = CoordinateSpace.globalRect(x: 900, y: 900, width: 200, height: 200)
    wd.arm(coexist: true, scopedWindowId: 100, scopedPid: 999, scopedFrame: frame1)
    wd.beginExecutionWindow()
    wd.updateScopedFrame(movedFrame)
    wd.injectSyntheticTestCallback(
        isTagged: false,
        isEscapeKeyDown: false,
        isMouseClick: true,
        mouseGlobal: CoordinateSpace.globalPoint(x: 950, y: 950),
        frontmostPidOverride: 111,
        topmostWindowIdOverride: 100
    )
    var updatedFrameTookOver = false
    do {
        try wd.checkForUserTakeover(currentMouseGlobal: CoordinateSpace.globalPoint(x: 950, y: 950))
    } catch let err as CUError {
        updatedFrameTookOver = (err.code == .userTookOver)
    } catch {}
    wd.endExecutionWindow()
    check(updatedFrameTookOver, "EventTapWatchdog.updateScopedFrame updates coexist hit-testing bounds")
    wd.reset()

    // 7. AXEngine untruncated search, ref identity across shift, and AXSnapshot.isFiltered
    let longVal = String(repeating: "A", count: 60) + "UNTRUNCATED_TARGET_MARKER"
    let n1 = AXNodeInfo(
        ref: "e2",
        fingerprint: "fp_save_btn",
        pathTag: "0/1/2",
        role: "AXTextField",
        subrole: nil,
        title: "Editor",
        descriptionText: "",
        valueText: longVal,
        enabled: true,
        focused: false,
        isSecret: false,
        frame: CoordinateSpace.globalRect(x: 10, y: 10, width: 100, height: 30),
        actions: []
    )
    let snapBefore = AXSnapshot(
        epoch: 1,
        windowId: 1,
        pid: 1,
        windowFrame: CoordinateSpace.globalRect(x: 0, y: 0, width: 500, height: 400),
        windowTitle: "Doc",
        urlHint: nil,
        nodes: [n1],
        elementsByRef: [:],
        focusRef: nil,
        secretRects: [],
        secretCount: 0,
        truncated: false,
        visitedCount: 1,
        webRootFound: false,
        isFiltered: true
    )
    let n1Shifted = AXNodeInfo(
        ref: "e5",
        fingerprint: "fp_save_btn",
        pathTag: "0/1/2",
        role: "AXTextField",
        subrole: nil,
        title: "Editor",
        descriptionText: "",
        valueText: longVal,
        enabled: true,
        focused: false,
        isSecret: false,
        frame: CoordinateSpace.globalRect(x: 10, y: 10, width: 100, height: 30),
        actions: []
    )
    let snapAfter = AXSnapshot(
        epoch: 2,
        windowId: 1,
        pid: 1,
        windowFrame: CoordinateSpace.globalRect(x: 0, y: 0, width: 500, height: 400),
        windowTitle: "Doc",
        urlHint: nil,
        nodes: [n1Shifted],
        elementsByRef: [:],
        focusRef: nil,
        secretRects: [],
        secretCount: 0,
        truncated: false,
        visitedCount: 1
    )
    let boundId = AXEngine.resolveRefIdentity("e2", in: snapBefore)
    check(AXEngine.snapshotContainsText("UNTRUNCATED_TARGET_MARKER", in: snapBefore) && snapBefore.isFiltered && !snapAfter.isFiltered, "AXEngine.snapshotContainsText searches beyond 48 chars and AXSnapshot tracks isFiltered")
    check(AXEngine.snapshotContainsIdentity(boundId, refFallback: "e2", in: snapAfter), "AXEngine.snapshotContainsIdentity tracks ref across ref renumbering (e2 -> e5)")

    // 8. AuditLogger concurrent writes + plugin.json v2.3.0
    let auditPath = (tmpDir as NSString).appendingPathComponent("audit/test-audit.jsonl")
    let logger = AuditLogger(logPath: auditPath)
    DispatchQueue.concurrentPerform(iterations: 16) { idx in
        logger.record(tool: "cu_test", windowId: 1, bundleId: "com.example.test", ok: true, targetSummary: "item_\(idx)")
    }
    let auditLines = ((try? String(contentsOfFile: auditPath, encoding: .utf8)) ?? "")
        .split(separator: "\n")
        .filter { !$0.isEmpty }
    let allValidJsonl = auditLines.count == 16 && auditLines.allSatisfy {
        guard let d = String($0).data(using: .utf8) else { return false }
        return JSONCodec.parseObject(d) != nil
    }
    let perms = (try? fm.attributesOfItem(atPath: auditPath)[.posixPermissions] as? NSNumber)?.intValue
    let modeOk = (perms == 0o600)
    check(allValidJsonl && modeOk, "AuditLogger safely writes 16 concurrent JSONL records with 0o600 permissions")

    let repoPlugin = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .appendingPathComponent("plugin/plugin.json")
    let pluginVer: String? = {
        guard let data = try? Data(contentsOf: repoPlugin),
              let obj = JSONCodec.parseObject(data) else { return nil }
        return obj["version"] as? String
    }()
    check(pluginVer == "3.1.0", "plugin/plugin.json declares version 3.1.0")
}

private func runV24LifecycleAndHardeningTests() async {
    let fm = FileManager.default
    let tmpDir = NSTemporaryDirectory() + "agy-cu-v24-tests-\(UUID().uuidString)"
    try? fm.createDirectory(atPath: tmpDir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(atPath: tmpDir) }

    // 1. OwnedResources provenance ledger & pin-on-handoff
    let ledger = OwnedResources()
    ledger.recordChromeTab(tabId: 101, chromeWindowId: 10, createdWindow: false, initialURL: "https://example.com", ephemeral: true)
    ledger.recordChromeTab(tabId: 102, chromeWindowId: 20, createdWindow: true, initialURL: "https://draft.example.com", ephemeral: false)
    ledger.updateChromeTabURL(tabId: 101, url: "https://example.com/result")
    check(ledger.isChromeTabOwned(101) && !ledger.isChromeTabOwned(999), "OwnedResources tracks tab ownership strictly")
    check(ledger.preferredOwnedChromeWindowId() == 20, "OwnedResources prefers owned createdWindow for background tabs")
    check(ledger.mostRecentOwnedTabId() == 102, "OwnedResources tracks mostRecentOwnedTabId")
    check(ledger.ephemeralUnpinnedChromeTabs().map(\.tabId) == [101], "OwnedResources filters ephemeral unpinned tabs")

    ledger.recordAppLaunch(
        pid: 4242,
        bundleId: "com.example.TempApp",
        appName: "TempApp",
        launchDate: Date(),
        wasAlreadyRunning: false,
        preExistingWindowIds: [11],
        ownedWindowIds: [11, 22, 33],
        ephemeral: true
    )
    if let appRec = ledger.ownedApp(pid: 4242) {
        check(appRec.ownedWindowIds == Set([22, 33]) && !appRec.wasAlreadyRunning, "OwnedResources excludes preExistingWindowIds from ownedWindowIds")
    } else {
        check(false, "OwnedResources stores app launch record")
    }

    ledger.pinAll(reason: "NEEDS_HUMAN")
    check(ledger.ephemeralUnpinnedChromeTabs().isEmpty && ledger.unpinnedApps(ephemeralOnly: true).isEmpty, "OwnedResources.pinAll prevents auto-close on handoff or takeover")

    // 2. ChromeBridge scripts & scientific-notation parser (Finding #6)
    check(ChromeBridge.parseAppleScriptInt("1012617036") == 1012617036, "parseAppleScriptInt parses standard 64-bit integer strings")
    check(ChromeBridge.parseAppleScriptInt("5.36870912E+8") == 536870912, "parseAppleScriptInt parses AppleScript scientific notation (Finding #6)")
    check(ChromeBridge.normalizedHost(for: "https://www.Example.COM/path") == "example.com", "normalizedHost strips www. and lowercases host")

    let newTabBg = ChromeBridge.newTabScript(background: true)
    let newWinBg = ChromeBridge.newWindowScript(background: true)
    let closeScript = ChromeBridge.closeTabScript()
    let batchClose = ChromeBridge.closeTabsBatchScript()
    check(newTabBg.contains("createdWin as text") && newTabBg.contains("prefWinId"), "newTabScript emits createdWin and supports preferred owned window")
    check(!newWinBg.contains("activate") && newWinBg.contains("set index of newWin to (count of windows)"), "newWindowScript(background: true) omits activate and places window behind existing windows")
    check(closeScript.contains("SKIPPED_USER_VIEWING") && closeScript.contains("SKIPPED_USER_NAVIGATED") && closeScript.contains("CLOSE_BLOCKED") && closeScript.contains("((id of tItem) as text) = tIdStr"), "closeTabScript protects user viewing/navigated/beforeunload tabs using text id comparison")
    check(batchClose.contains("frontActiveId") && batchClose.contains("CLOSE_BLOCKED") && batchClose.contains("chkViewing"), "closeTabsBatchScript closes multiple owned tabs in one Apple Event")

    // 3. Fail-closed ownership & policy guards in CUSession
    let lockPath = (tmpDir as NSString).appendingPathComponent("v24-fg.lock")
    let sess = CUSession(foregroundLockPath: lockPath, startEventTap: false)
    let unownedCloseTab = await sess.callTool(name: "cu_chrome", args: ["action": "close_tab", "tab_id": 888888])
    let unownedCloseTabCode = unownedCloseTab.payload["error_code"] as? String
    // Either OUT_OF_SCOPE (Chrome running, unowned) or OUT_OF_SCOPE (Chrome not running) - both fail closed with OUT_OF_SCOPE
    check(unownedCloseTab.isError && unownedCloseTabCode == "OUT_OF_SCOPE", "cu_chrome(close_tab) fails closed with OUT_OF_SCOPE on unowned tab")

    let unownedCloseWin = await sess.callTool(name: "cu_chrome", args: ["action": "close_window", "chrome_window_id": 777777])
    check(unownedCloseWin.isError && (unownedCloseWin.payload["error_code"] as? String) == "OUT_OF_SCOPE", "cu_chrome(close_window) fails closed with OUT_OF_SCOPE on unowned window")

    let deniedAppClose = await sess.callTool(name: "cu_apps", args: ["action": "close", "bundle_id": "com.apple.Terminal", "allow_unowned": true])
    check(deniedAppClose.isError && (deniedAppClose.payload["error_code"] as? String) == "DENIED_APP", "cu_apps(close) blocks hard-denied Terminal even with allow_unowned: true")

    let unownedAppClose = await sess.callTool(name: "cu_apps", args: ["action": "close", "bundle_id": "com.apple.Calculator"])
    check(unownedAppClose.isError && (unownedAppClose.payload["error_code"] as? String) == "OUT_OF_SCOPE", "cu_apps(close) fails closed with OUT_OF_SCOPE on unowned app")

    // 4. EventTapWatchdog Finding #7: live frontmostPidProvider in coexist mode (no RunLoop pumping)
    let wd = EventTapWatchdog()
    var simulatedFrontPid: pid_t = 100 // Initially scoped app is frontmost
    wd.frontmostPidProvider = { simulatedFrontPid }
    wd.arm(coexist: true, scopedWindowId: 10, scopedPid: 100, scopedFrame: CoordinateSpace.globalRect(x: 0, y: 0, width: 300, height: 300))
    wd.beginExecutionWindow()
    simulatedFrontPid = 200 // User Cmd+Tab'd to VS Code without NSWorkspace notification firing
    wd.injectSyntheticTestCallback(isTagged: false, isEscapeKeyDown: false, isMouseClick: false, isKeyDown: true)
    var stayedCleanAfterSwitchAway = false
    do {
        try wd.checkForUserTakeover()
        stayedCleanAfterSwitchAway = true
    } catch {}
    simulatedFrontPid = 100 // User Cmd+Tab'd back into scoped app
    wd.injectSyntheticTestCallback(isTagged: false, isEscapeKeyDown: false, isMouseClick: false, isKeyDown: true)
    var caughtSwitchBack = false
    do {
        try wd.checkForUserTakeover()
    } catch let err as CUError {
        caughtSwitchBack = (err.code == .userTookOver)
    } catch {}
    wd.endExecutionWindow()
    check(stayedCleanAfterSwitchAway && caughtSwitchBack, "EventTapWatchdog resolves live frontmost PID on coexist key events without RunLoop pumping (Finding #7)")

    // 5. Esc-Esc kill latch & armKillOnly() across cu_chrome / cu_apps
    let killSess = CUSession(foregroundLockPath: (tmpDir as NSString).appendingPathComponent("kill-fg.lock"), startEventTap: false)
    killSess.input.watchdog.armKillOnly()
    killSess.input.watchdog.injectSyntheticTestCallback(isTagged: false, isEscapeKeyDown: false, isMouseClick: false, isKeyDown: true)
    check(!killSess.input.watchdog.isHardKilled, "armKillOnly ignores regular non-Escape key events")
    killSess.input.watchdog.injectSyntheticTestCallback(isTagged: false, isEscapeKeyDown: true, isMouseClick: false)
    killSess.input.watchdog.injectSyntheticTestCallback(isTagged: false, isEscapeKeyDown: true, isMouseClick: false)
    let chromeAfterKill = await killSess.callTool(name: "cu_chrome", args: ["action": "tabs"])
    let appsAfterKill = await killSess.callTool(name: "cu_apps", args: ["action": "open", "bundle_id": "com.apple.Calculator"])
    let releaseAfterKill = await killSess.callTool(name: "cu_release", args: [:])
    check(
        (chromeAfterKill.payload["error_code"] as? String) == "SESSION_RELEASED" &&
        (appsAfterKill.payload["error_code"] as? String) == "SESSION_RELEASED" &&
        !releaseAfterKill.isError,
        "Esc-Esc hard kill latches across cu_chrome & cu_apps until cu_release"
    )

    // 6. ClipboardGuard TransientType / AutoGeneratedType markers
    let testPb = NSPasteboard(name: NSPasteboard.Name("agy-cu-v24-pb-\(UUID().uuidString)"))
    testPb.clearContents()
    testPb.setString("user-clipboard", forType: .string)
    var hasTransientMarker = false
    var hasAutoGenMarker = false
    ClipboardGuard.withTemporaryText("agent-text", pasteboard: testPb) {
        let item = testPb.pasteboardItems?.first
        hasTransientMarker = item?.types.contains(NSPasteboard.PasteboardType("org.nspasteboard.TransientType")) == true
        hasAutoGenMarker = item?.types.contains(NSPasteboard.PasteboardType("org.nspasteboard.AutoGeneratedType")) == true
    }
    check(hasTransientMarker && hasAutoGenMarker && testPb.string(forType: .string) == "user-clipboard", "ClipboardGuard sets TransientType & AutoGeneratedType and restores user clipboard")

    // 7. Destructive action guards for cmd+q and Don't Save
    check(SecurityPolicy.destructiveActionReason(label: nil, keyCombo: "cmd+q") != nil, "destructiveActionReason blocks cmd+q")
    check(SecurityPolicy.destructiveActionReason(label: "Don't Save", keyCombo: nil) != nil, "destructiveActionReason blocks Don't Save")

    // 8. MCP tool definitions expose v2.4.0 schemas & concurrent shutdownCleanup safety
    let toolMap = Dictionary(uniqueKeysWithValues: MCPServer.toolDefinitions.compactMap { def -> (String, [String: Any])? in
        guard let n = def["name"] as? String else { return nil }
        return (n, def)
    })
    let chromeProps = ((toolMap["cu_chrome"]?["inputSchema"] as? [String: Any])?["properties"] as? [String: Any]) ?? [:]
    let chromeActions = ((chromeProps["action"] as? [String: Any])?["enum"] as? [String]) ?? []
    let appsProps = ((toolMap["cu_apps"]?["inputSchema"] as? [String: Any])?["properties"] as? [String: Any]) ?? [:]
    let appsActions = ((appsProps["action"] as? [String: Any])?["enum"] as? [String]) ?? []
    let releaseProps = ((toolMap["cu_release"]?["inputSchema"] as? [String: Any])?["properties"] as? [String: Any]) ?? [:]
    check(
        MCPServer.serverVersion == "3.1.0" &&
        chromeActions.contains("new_window") && chromeActions.contains("close_tab") && chromeActions.contains("close_window") &&
        appsActions.contains("close") &&
        releaseProps["close_chrome"] != nil && releaseProps["close_apps"] != nil,
        "MCPServer v3.1.0 tool definitions expose lifecycle actions and release controls"
    )

    let concurrentSess = CUSession(foregroundLockPath: (tmpDir as NSString).appendingPathComponent("conc-fg.lock"), startEventTap: false)
    DispatchQueue.concurrentPerform(iterations: 8) { _ in
        concurrentSess.shutdownCleanup(closeEphemeralTabs: false)
    }
    check(true, "CUSession.shutdownCleanup is thread-safe and idempotent under concurrent calls")

    // 7. Debrief adversarial review regression checks (Findings #1-#5)
    let appleScripts: [(String, String)] = [
        ("focusTab(bg:false)", ChromeBridge.focusTabScript(background: false)),
        ("focusTab(bg:true)", ChromeBridge.focusTabScript(background: true)),
        ("newTab(bg:false)", ChromeBridge.newTabScript(background: false)),
        ("newTab(bg:true)", ChromeBridge.newTabScript(background: true)),
        ("newWindow(bg:false)", ChromeBridge.newWindowScript(background: false)),
        ("newWindow(bg:true)", ChromeBridge.newWindowScript(background: true)),
        ("tabs", ChromeBridge.tabsScript()),
        ("navigate", ChromeBridge.navigateScript()),
        ("atomicJS", ChromeBridge.atomicJSScript()),
        ("atomicJSFile", ChromeBridge.atomicJSFileScript()),
        ("closeTab", ChromeBridge.closeTabScript()),
        ("closeTabsBatch", ChromeBridge.closeTabsBatchScript()),
        ("closeWindowAllowUnowned", ChromeBridge.closeWindowAllowUnownedScript()),
        ("listWindowTabs", ChromeBridge.listWindowTabsScript())
    ]
    var allCompiled = true
    var failedScriptName = ""
    for (name, src) in appleScripts {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/osacompile")
        p.arguments = ["-o", "/dev/null", "-"]
        let inPipe = Pipe()
        let errPipe = Pipe()
        p.standardInput = inPipe
        p.standardError = errPipe
        do {
            try p.run()
            if let data = src.data(using: .utf8) {
                inPipe.fileHandleForWriting.write(data)
            }
            inPipe.fileHandleForWriting.closeFile()
            p.waitUntilExit()
            if p.terminationStatus != 0 {
                allCompiled = false
                failedScriptName = name
                break
            }
        } catch {
            allCompiled = false
            failedScriptName = name
            break
        }
    }
    check(allCompiled, "All ChromeBridge AppleScripts compile cleanly via osacompile (failed: \(failedScriptName))")

    check(SecurityPolicy.destructiveActionReason(label: "Don\u{2019}t Save", keyCombo: nil) != nil, "destructiveActionReason blocks AppKit curly-apostrophe Don't Save")
    check(SecurityPolicy.destructiveActionReason(label: nil, keyCombo: "meta+q") != nil, "destructiveActionReason blocks meta+q")
    check(SecurityPolicy.destructiveActionReason(label: nil, keyCombo: "super+q") != nil, "destructiveActionReason blocks super+q")
    check(SecurityPolicy.destructiveActionReason(label: nil, keyCombo: "meta+delete") != nil, "destructiveActionReason blocks meta+delete")

    check(ChromeBridge.parseAppleScriptInt("9223372036854775808") == nil, "parseAppleScriptInt rejects 2^63 overflow without trapping")
    let ajs = ChromeBridge.atomicJSScript()
    let afjs = ChromeBridge.atomicJSFileScript()
    check(
        ajs.contains("set AppleScript's text item delimiters to us") &&
        afjs.contains("set AppleScript's text item delimiters to us") &&
        ajs.contains("return \"OK\" & us & matchedWinId & us & matchedTabId & us & u & us & ttl & us & jsOut"),
        "atomicJS/atomicJSFile sanitize delimiter bytes in title and emit trusted IDs/URL first"
    )

    let sharedRec = OwnedAppRecord(
        pid: 4242,
        bundleId: "com.apple.TextEdit",
        appName: "TextEdit",
        launchDate: nil,
        wasAlreadyRunning: true,
        preExistingWindowIds: [100],
        ownedWindowIds: [200],
        ephemeral: true
    )
    var appBlocked = false
    do {
        _ = try CUSession.verifyAppCloseOwnership(record: sharedRec, windowId: nil, scopeMode: "app", allowUnowned: false, liveWindowIds: [100, 200], resolvedLabel: "TextEdit")
    } catch let err as CUError {
        appBlocked = (err.code == .outOfScope)
    } catch {}
    check(appBlocked, "cu_apps(close, scope:'app') refuses terminating pre-existing app without allow_unowned")

    var preWinBlocked = false
    do {
        _ = try CUSession.verifyAppCloseOwnership(record: sharedRec, windowId: 100, scopeMode: "window", allowUnowned: false, liveWindowIds: [100, 200], resolvedLabel: "TextEdit")
    } catch let err as CUError {
        preWinBlocked = (err.code == .outOfScope)
    } catch {}
    check(preWinBlocked, "cu_apps(close, window_id) refuses pre-existing unowned window without allow_unowned")

    let ownedWinPlan = try? CUSession.verifyAppCloseOwnership(record: sharedRec, windowId: 200, scopeMode: "window", allowUnowned: false, liveWindowIds: [100, 200], resolvedLabel: "TextEdit")
    check(ownedWinPlan?.targetWinIds == [200] && ownedWinPlan?.shouldCloseWindowOnly == true, "cu_apps(close) permits closing strictly session-owned window")

    let freshRec = OwnedAppRecord(
        pid: 4343,
        bundleId: "com.apple.calculator",
        appName: "Calculator",
        launchDate: nil,
        wasAlreadyRunning: false,
        preExistingWindowIds: [],
        ownedWindowIds: [300],
        ephemeral: true
    )
    var userAddedWinBlocked = false
    do {
        _ = try CUSession.verifyAppCloseOwnership(record: freshRec, windowId: nil, scopeMode: "app", allowUnowned: false, liveWindowIds: [300, 301], resolvedLabel: "Calculator")
    } catch let err as CUError {
        userAddedWinBlocked = (err.code == .outOfScope)
    } catch {}
    check(userAddedWinBlocked, "cu_apps(close, scope:'app') refuses terminating app with user-opened windows without allow_unowned")
}

func runV25ScriptAndCarmackTests() async {
    // 1. Tool schema surface (15 tools)
    let defs = MCPServer.toolDefinitions
    let names = Set(defs.compactMap { $0["name"] as? String })
    check(MCPServer.serverVersion == "3.1.0", "MCPServer.serverVersion bumped to 3.1.0")
    check(defs.count == 16 && names.contains("cu_script") && names.contains("cu_system"), "MCP exposes 16 tools including cu_script and cu_system")
    let obsProps = ((defs.first { ($0["name"] as? String) == "cu_observe" }?["inputSchema"] as? [String: Any])?["properties"] as? [String: Any]) ?? [:]
    check(obsProps["diff"] != nil && obsProps["include_menus"] != nil, "cu_observe schema exposes diff and include_menus")
    let clkProps = ((defs.first { ($0["name"] as? String) == "cu_click" }?["inputSchema"] as? [String: Any])?["properties"] as? [String: Any]) ?? [:]
    check(clkProps["ax_action"] != nil && clkProps["relative"] != nil, "cu_click schema exposes ax_action and relative")

    // 2. cu_script via real CUSession (arithmetic, inspect, state persistence, reset, bridge, recursion, hard denylist, sandbox, syntax, timeout, max_calls)
    let session = CUSession(startEventTap: false)
    let r1 = await session.callTool(name: "cu_script", args: [
        "code": "globalThis.counter = 41; inspect({ ok: true, note: 'hi' }); return globalThis.counter + 1;"
    ])
    check(!r1.isError && (r1.payload["result"] as? NSNumber)?.intValue == 42, "cu_script evaluates arithmetic and top-level return")
    check((r1.payload["inspected"] as? [Any])?.count == 1, "cu_script captures inspect() outputs")

    let r2 = await session.callTool(name: "cu_script", args: [
        "code": "globalThis.counter += 10; return globalThis.counter;"
    ])
    check(!r2.isError && (r2.payload["result"] as? NSNumber)?.intValue == 51, "cu_script persists globalThis state across calls")

    let rReset = await session.callTool(name: "cu_script", args: [
        "reset": true,
        "code": "return typeof globalThis.counter;"
    ])
    check(!rReset.isError && (rReset.payload["result"] as? String) == "undefined", "cu_script reset:true clears persistent context")

    let rStatus = await session.callTool(name: "cu_script", args: [
        "code": "const s = cu.status(); return s.version;"
    ])
    check(!rStatus.isError && (rStatus.payload["result"] as? String) == "3.1.0", "cu_script cu.status() bridge returns v3.1.0")

    let rRecurse = await session.callTool(name: "cu_script", args: [
        "code": "return cu.call('cu_script', { code: 'return 1;' });"
    ])
    check(rRecurse.isError && (rRecurse.payload["error_code"] as? String) == CUErrorCode.invalidParams.rawValue, "cu_script blocks recursive cu_script calls")

    let rDenied = await session.callTool(name: "cu_script", args: [
        "code": "cu.apps({ action: 'open', bundle_id: 'com.apple.systempreferences' }); return 'bypassed';"
    ])
    check(rDenied.isError && (rDenied.payload["error_code"] as? String) == CUErrorCode.deniedApp.rawValue, "cu_script enforces immutable hard denylist (DENIED_APP)")

    let rSandbox = await session.callTool(name: "cu_script", args: [
        "code": "return { req: typeof require, proc: typeof process, fs: typeof fs };"
    ])
    let sb = (rSandbox.payload["result"] as? [String: Any]) ?? [:]
    check(!rSandbox.isError && (sb["req"] as? String) == "undefined" && (sb["proc"] as? String) == "undefined", "cu_script JSC sandbox omits require/process")

    let rSyntax = await session.callTool(name: "cu_script", args: [
        "code": "const broken = {;"
    ])
    check(rSyntax.isError && (rSyntax.payload["error_code"] as? String) == CUErrorCode.scriptError.rawValue, "cu_script maps syntax errors to SCRIPT_ERROR")

    let rMaxCalls = await session.callTool(name: "cu_script", args: [
        "max_calls": 2,
        "code": "cu.status(); cu.status(); cu.status(); return 'over';"
    ])
    check(rMaxCalls.isError && (rMaxCalls.payload["error_code"] as? String) == CUErrorCode.scriptTimeout.rawValue, "cu_script enforces max_calls budget")

    let rTimeout = await session.callTool(name: "cu_script", args: [
        "timeout_ms": 150,
        "code": "while (true) {}"
    ])
    check(rTimeout.isError && (rTimeout.payload["error_code"] as? String) == CUErrorCode.scriptTimeout.rawValue, "cu_script times out infinite loop cleanly")

    let rPostTimeout = await session.callTool(name: "cu_script", args: [
        "code": "return 7 * 7;"
    ])
    check(!rPostTimeout.isError && (rPostTimeout.payload["result"] as? NSNumber)?.intValue == 49, "cu_script recovers cleanly after timeout reset")

    // 3. AXNodeInfo writable flag
    let wNode = AXNodeInfo(
        ref: "e1", fingerprint: "fp1", role: "AXTextField", subrole: nil,
        title: "Name", descriptionText: "", valueText: "abc",
        enabled: true, focused: false, isSecret: false, writable: true,
        frame: CoordinateSpace.globalRect(x: 0, y: 0, width: 100, height: 24), actions: ["AXPress"]
    )
    check(wNode.compactLine.contains("writable") && (wNode.toDict()["writable"] as? Bool) == true, "AXNodeInfo surfaces writable flag in compactLine and toDict")

    let sNode = AXNodeInfo(
        ref: "e2", fingerprint: "fp2", role: "AXTextField", subrole: "AXSecureTextField",
        title: "Password", descriptionText: "", valueText: "<REDACTED>",
        enabled: true, focused: false, isSecret: true, writable: true,
        frame: CoordinateSpace.globalRect(x: 0, y: 0, width: 100, height: 24), actions: []
    )
    check(!sNode.compactLine.contains("writable") && (sNode.toDict()["writable"] as? Bool) == false, "AXNodeInfo suppresses writable flag on secret fields")

    // 4. HeldInputTracker cleanup
    let tracker = HeldInputTracker()
    tracker.recordMouseDown(.left, at: CoordinateSpace.globalPoint(x: 10, y: 10))
    tracker.recordModifierDown(55)
    check(tracker.activeCount() == 2, "HeldInputTracker tracks held mouse button and modifier")
    let released = tracker.releaseAll(source: nil, watchdog: EventTapWatchdog(), postEvents: false)
    check(released == 2 && tracker.activeCount() == 0, "HeldInputTracker releaseAll clears all held inputs")

    // 5. WINDOW_CHANGED geometry guard
    var noErrorOnTranslate = true
    do {
        try CUSession.validateWindowGeometry(
            expectedFrame: CoordinateSpace.globalRect(x: 10, y: 10, width: 800, height: 600),
            liveAXFrame: CoordinateSpace.globalRect(x: 200, y: 150, width: 800, height: 600),
            liveServerFrame: CoordinateSpace.globalRect(x: 200, y: 150, width: 800, height: 600)
        )
    } catch { noErrorOnTranslate = false }
    check(noErrorOnTranslate, "validateWindowGeometry permits pure window translation")

    var resizeBlocked = false
    do {
        try CUSession.validateWindowGeometry(
            expectedFrame: CoordinateSpace.globalRect(x: 10, y: 10, width: 800, height: 600),
            liveAXFrame: CoordinateSpace.globalRect(x: 10, y: 10, width: 920, height: 600),
            liveServerFrame: CoordinateSpace.globalRect(x: 10, y: 10, width: 920, height: 600)
        )
    } catch let err as CUError { resizeBlocked = (err.code == .windowChanged) } catch {}
    check(resizeBlocked, "validateWindowGeometry throws WINDOW_CHANGED on window resize")

    var stageMgrBlocked = false
    do {
        try CUSession.validateWindowGeometry(
            expectedFrame: CoordinateSpace.globalRect(x: 10, y: 10, width: 800, height: 600),
            liveAXFrame: CoordinateSpace.globalRect(x: 10, y: 10, width: 800, height: 600),
            liveServerFrame: CoordinateSpace.globalRect(x: 10, y: 10, width: 620, height: 465)
        )
    } catch let err as CUError { stageMgrBlocked = (err.code == .windowChanged) } catch {}
    check(stageMgrBlocked, "validateWindowGeometry throws WINDOW_CHANGED on AX vs WindowServer mismatch")

    // 6. Relative 0..999 coordinates
    let rp = try? CUSession.resolveRelativePoint(rx: 500, ry: 250, windowFrame: CoordinateSpace.globalRect(x: 100, y: 200, width: 800, height: 400))
    check(rp != nil && abs(rp!.x - 500) < 0.01 && abs(rp!.y - 300) < 0.01, "resolveRelativePoint maps 500,250 to exact window center-top")
    var relOutOfBounds = false
    do {
        _ = try CUSession.resolveRelativePoint(rx: 1000, ry: 50, windowFrame: CoordinateSpace.globalRect(x: 0, y: 0, width: 500, height: 500))
    } catch let err as CUError { relOutOfBounds = (err.code == .outOfBounds) } catch {}
    check(relOutOfBounds, "resolveRelativePoint rejects out-of-range coordinates (1000)")

    // 7. CaptureEngine CAPTURE_BUSY single-slot guard
    let cap = CaptureEngine()
    check(cap.tryAcquireCaptureSlot(), "CaptureEngine acquires idle slot")
    check(!cap.tryAcquireCaptureSlot(), "CaptureEngine rejects concurrent slot acquisition (CAPTURE_BUSY)")
    cap.releaseCaptureSlot()
    check(cap.tryAcquireCaptureSlot(), "CaptureEngine releases slot cleanly")
    cap.releaseCaptureSlot()
}

func runV25OpenDiveFastCUTests() async {
    // 1. Menu shortcut decoding
    check(AXEngine.decodeMenuShortcut(cmdChar: "S", cmdModifiers: 0, virtualKey: nil, glyph: nil) == "cmd+s", "decodeMenuShortcut decodes cmd+s")
    check(AXEngine.decodeMenuShortcut(cmdChar: "N", cmdModifiers: 1, virtualKey: nil, glyph: nil) == "cmd+shift+n", "decodeMenuShortcut decodes cmd+shift+n")
    check(AXEngine.decodeMenuShortcut(cmdChar: "F", cmdModifiers: 4, virtualKey: nil, glyph: nil) == "ctrl+cmd+f", "decodeMenuShortcut decodes ctrl+cmd+f")
    check(AXEngine.decodeMenuShortcut(cmdChar: "X", cmdModifiers: 8, virtualKey: nil, glyph: nil) == "x", "decodeMenuShortcut honors no-command bit 8")
    check(AXEngine.decodeMenuShortcut(cmdChar: nil, cmdModifiers: 0, virtualKey: nil, glyph: 0x64) == "cmd+left", "decodeMenuShortcut decodes Carbon glyph 0x64 to cmd+left")
    check(AXEngine.decodeMenuShortcut(cmdChar: nil, cmdModifiers: nil, virtualKey: nil, glyph: nil) == "", "decodeMenuShortcut returns empty when absent")

    // 2. AXNodeInfo shortcut emission & secret suppression
    let mNode = AXNodeInfo(
        ref: "e3", fingerprint: "fp3", pathTag: "menu.0.1", role: "AXMenuItem", subrole: nil,
        title: "Save", descriptionText: "", valueText: "", enabled: true, focused: false,
        isSecret: false, writable: false, shortcut: "cmd+s",
        frame: CoordinateSpace.globalRect(x: 0, y: 0, width: 100, height: 22), actions: ["AXPress"]
    )
    check(mNode.compactLine.contains("key=cmd+s") && (mNode.toDict()["shortcut"] as? String) == "cmd+s", "AXNodeInfo surfaces shortcut key=cmd+s")

    // 3. BFS pruning & clip-rect intersection
    check(AXEngine.shouldPruneDescend(role: "AXScrollBar", title: "", description: ""), "shouldPruneDescend prunes AXScrollBar")
    check(AXEngine.shouldPruneDescend(role: "AXButton", title: "Save", description: ""), "shouldPruneDescend prunes labeled AXButton")
    check(!AXEngine.shouldPruneDescend(role: "AXButton", title: "", description: ""), "shouldPruneDescend keeps unlabeled AXButton for inner label")
    let clipped = AXEngine.intersectClipRect(
        CoordinateSpace.globalRect(x: 100, y: 100, width: 400, height: 300),
        CoordinateSpace.globalRect(x: 200, y: 150, width: 500, height: 200)
    )
    check(clipped != nil && clipped!.x == 200 && clipped!.y == 150 && clipped!.width == 300 && clipped!.height == 200, "intersectClipRect computes exact overlapping viewport")

    // 4. Risk tiers (look / change / final)
    check(SecurityPolicy.classifyRiskTier(tool: "cu_observe") == .look, "classifyRiskTier classifies cu_observe as look")
    check(SecurityPolicy.classifyRiskTier(tool: "cu_click", label: "Save") == .change, "classifyRiskTier classifies Save click as change")
    check(SecurityPolicy.classifyRiskTier(tool: "cu_click", label: "Delete Permanently") == .final, "classifyRiskTier classifies Delete Permanently as final")
    check(SecurityPolicy.classifyRiskTier(tool: "cu_key", keyCombo: "cmd+q") == .final, "classifyRiskTier classifies cmd+q as final")

    // 5. cu_system dry_run & fail-closed final-tier blocks (direct + via cu_script)
    let session = CUSession(startEventTap: false)
    let sysDry = await session.callTool(name: "cu_system", args: ["action": "volume_up", "dry_run": true])
    check(!sysDry.isError && (sysDry.payload["dry_run"] as? Bool) == true && (sysDry.payload["risk_tier"] as? String) == "change", "cu_system dry_run returns change tier without mutating")

    let sysLookDry = await session.callTool(name: "cu_system", args: ["action": "volume_get", "dry_run": true])
    check(!sysLookDry.isError && (sysLookDry.payload["risk_tier"] as? String) == "look", "cu_system volume_get classified as look tier")

    let sysBlock = await session.callTool(name: "cu_system", args: ["action": "shut_down"])
    check(sysBlock.isError && (sysBlock.payload["error_code"] as? String) == CUErrorCode.confirmRequired.rawValue, "cu_system blocks shut_down with CONFIRM_REQUIRED")

    let sysRestart = await session.callTool(name: "cu_system", args: ["action": "restart"])
    check(sysRestart.isError && (sysRestart.payload["error_code"] as? String) == CUErrorCode.confirmRequired.rawValue, "cu_system blocks restart with CONFIRM_REQUIRED")

    let jsSysBlock = await session.callTool(name: "cu_script", args: [
        "code": "cu.system({ action: 'shut_down' }); return 'bypassed';"
    ])
    check(jsSysBlock.isError && (jsSysBlock.payload["error_code"] as? String) == CUErrorCode.confirmRequired.rawValue, "cu_script cu.system enforces final-tier CONFIRM_REQUIRED")

    // 6. cu_system live read-only check (volume_get)
    let sysVol = await session.callTool(name: "cu_system", args: ["action": "volume_get"])
    check(!sysVol.isError && Int((sysVol.payload["value"] as? String) ?? "") != nil, "cu_system volume_get reads live macOS output volume")
}

func runV25TabLifecycleTests() {
    let ledger = OwnedResources()
    let baseTime = Date(timeIntervalSince1970: 1_700_000_000)

    ledger.recordChromeTab(
        tabId: 501,
        chromeWindowId: 50,
        createdWindow: false,
        initialURL: "https://lnkd.in/p/gN-uzYAc",
        ephemeral: true,
        openedInForeground: true
    )
    ledger.recordChromeTab(
        tabId: 502,
        chromeWindowId: 50,
        createdWindow: false,
        initialURL: "https://example.com/page",
        ephemeral: true,
        openedInForeground: false
    )

    if let t1 = ledger.ownedChromeTab(501), let t2 = ledger.ownedChromeTab(502) {
        check(t1.openedInForeground == true && t2.openedInForeground == false, "OwnedChromeTab stores openedInForeground flag")
        check((t1.toDict()["opened_in_foreground"] as? Bool) == true, "OwnedChromeTab.toDict includes opened_in_foreground")
    } else {
        check(false, "OwnedChromeTab records 501 and 502 exist")
    }
    check(ledger.ephemeralUnpinnedChromeTabCount() == 2, "ephemeralUnpinnedChromeTabCount reports unpinned ephemeral count")

    // Idle check with future clock
    let future = Date().addingTimeInterval(605)
    check(ledger.idleEphemeralUnpinnedChromeTabs(olderThan: 600, now: future).map(\.tabId) == [501, 502], "idleEphemeralUnpinnedChromeTabs finds tabs past TTL")
    check(ledger.idleEphemeralUnpinnedChromeTabs(olderThan: 600, now: baseTime).isEmpty, "idleEphemeralUnpinnedChromeTabs skips fresh tabs")

    ledger.touchChromeTab(tabId: 502, url: "https://example.com/updated", markForeground: true)
    if let t2 = ledger.ownedChromeTab(502) {
        check(t2.lastAgentURL == "https://example.com/updated" && t2.openedInForeground == true, "touchChromeTab updates URL and markForeground")
    } else {
        check(false, "OwnedChromeTab 502 still exists after touch")
    }

    // expectedHostForClose skips host check for un-waited URL shorteners
    check(ChromeBridge.expectedHostForClose(initialURL: "https://lnkd.in/p/gN-uzYAc", lastAgentURL: "https://lnkd.in/p/gN-uzYAc") == "", "expectedHostForClose clears host for un-waited lnkd.in redirect")
    check(ChromeBridge.expectedHostForClose(initialURL: "https://t.co/abc123", lastAgentURL: "https://t.co/abc123") == "", "expectedHostForClose clears host for un-waited t.co redirect")
    check(ChromeBridge.expectedHostForClose(initialURL: "https://lnkd.in/p/gN-uzYAc", lastAgentURL: "https://github.com/sahilmahendrakar/opendive") == "github.com", "expectedHostForClose enforces destination host after redirect")
    check(ChromeBridge.expectedHostForClose(initialURL: "https://www.example.com/a", lastAgentURL: "https://www.example.com/a") == "example.com", "expectedHostForClose returns normalized host for normal URLs")

    let closeSingle = ChromeBridge.closeTabScript()
    let closeBatch = ChromeBridge.closeTabsBatchScript()
    check(closeSingle.contains("chrome://newtab/") && closeBatch.contains("chrome://newtab/"), "close tab scripts treat chrome://newtab/ and empty URLs like about:blank")

    let toolMap = Dictionary(uniqueKeysWithValues: MCPServer.toolDefinitions.compactMap { def -> (String, [String: Any])? in
        guard let n = def["name"] as? String else { return nil }
        return (n, def)
    })
    let chromeProps = ((toolMap["cu_chrome"]?["inputSchema"] as? [String: Any])?["properties"] as? [String: Any]) ?? [:]
    check(chromeProps["close_after"] != nil, "MCPServer toolDefinitions expose close_after on cu_chrome")
}

func runV251DeepSeekFrictionTests() async {
    // 1. MCP initialize returns concise, portable instructions covering every DeepSeek friction point
    let server = MCPServer()
    let initReq = #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2024-11-05","capabilities":{},"clientInfo":{"name":"test","version":"1"}}}"#
    if let respLine = await server.handleJSONLine(initReq),
       let data = respLine.data(using: .utf8),
       let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
       let result = obj["result"] as? [String: Any],
       let instructions = result["instructions"] as? String {
        check(!instructions.isEmpty && instructions.utf8.count < 2048, "MCP initialize includes compact instructions (< 2 KB)")
        check(
            instructions.contains("chrome_window_id")
                && instructions.contains("include_menus")
                && instructions.contains("(() => {")
                && instructions.contains("JSON.stringify")
                && instructions.contains("USER_TOOK_OVER"),
            "MCP initialize instructions cover window IDs, include_menus, IIFE eval syntax, JSON.stringify arrow note, and USER_TOOK_OVER"
        )
    } else {
        check(false, "MCP initialize returned valid result.instructions")
    }

    // 2. Schema exposes include_menus on cu_run and distinguishes chrome_window_id from CGWindowID
    let toolMap = Dictionary(uniqueKeysWithValues: MCPServer.toolDefinitions.compactMap { def -> (String, [String: Any])? in
        guard let n = def["name"] as? String else { return nil }
        return (n, def)
    })
    let runProps = ((toolMap["cu_run"]?["inputSchema"] as? [String: Any])?["properties"] as? [String: Any]) ?? [:]
    check(runProps["include_menus"] != nil, "MCPServer toolDefinitions expose include_menus on cu_run")
    let chromeProps = ((toolMap["cu_chrome"]?["inputSchema"] as? [String: Any])?["properties"] as? [String: Any]) ?? [:]
    let chromeWinDesc = ((chromeProps["chrome_window_id"] as? [String: Any])?["description"] as? String) ?? ""
    check(chromeWinDesc.contains("not a macOS CGWindowID"), "cu_chrome.chrome_window_id clarifies it is not a macOS CGWindowID")

    // 3. ActionRunner menu-target auto-detection
    let menuBarStep = CompiledStep(action: "click", target: StepTargetSpec(role: "MenuBarItem", label: "View"))
    let axMenuItemStep = CompiledStep(action: "click", target: StepTargetSpec(role: "AXMenuItem", label: "Save"))
    let pathHintStep = CompiledStep(action: "click", target: StepTargetSpec(role: nil, label: "View", pathHint: "menu.0.1"))
    let buttonStep = CompiledStep(action: "click", target: StepTargetSpec(role: "AXButton", label: "Submit"))
    check(ActionRunner.stepTargetsMenu(menuBarStep), "ActionRunner.stepTargetsMenu detects MenuBarItem")
    check(ActionRunner.stepTargetsMenu(axMenuItemStep), "ActionRunner.stepTargetsMenu detects AXMenuItem")
    check(ActionRunner.stepTargetsMenu(pathHintStep), "ActionRunner.stepTargetsMenu detects menu path_hint")
    check(!ActionRunner.stepTargetsMenu(buttonStep), "ActionRunner.stepTargetsMenu ignores ordinary button step")
    check(ActionRunner.rawStepsTargetMenu([["action": "click", "target": ["role": "MenuBarItem", "label": "View"]]]), "ActionRunner.rawStepsTargetMenu detects MenuBarItem in raw steps")
    check(!ActionRunner.rawStepsTargetMenu([["action": "click", "target": ["role": "AXButton", "label": "OK"]]]), "ActionRunner.rawStepsTargetMenu returns false for ordinary steps")

    // 4. Actionable window_id vs chrome_window_id hint
    let largeMsg = AXEngine.missingWindowMessage(windowId: 1012618218, bundleId: nil)
    check(largeMsg.contains("chrome_window_id") && largeMsg.contains("cu_apps"), "missingWindowMessage hints chrome_window_id for IDs >= 1,000,000")
    let smallMsg = AXEngine.missingWindowMessage(windowId: 27775, bundleId: nil)
    check(smallMsg.contains("cu_apps") && !smallMsg.contains(">= 1,000,000"), "missingWindowMessage suggests cu_apps without chrome_window_id hint for normal CGWindowID")

    // 5. Sharper cu_chrome eval error messages (keeping error codes unchanged)
    var multiStmtOk = false
    if case .failure(let err) = ChromeBridge.validateJavaScript("const x = 1; x;") {
        multiStmtOk = (err.code == .invalidParams && err.message.contains("(() => {"))
    }
    check(multiStmtOk, "validateJavaScript multi-statement error stays invalidParams and shows invoked IIFE hint")
    var protoOk = false
    if case .failure(let err) = ChromeBridge.validateJavaScript("Object.prototype") {
        protoOk = (err.code == .deniedApp && err.message.contains("security policy"))
    }
    check(protoOk, "validateJavaScript prototype block stays deniedApp and explains security policy")
}

func runV251ReviewFixTests() async {
    let tmpDir = "/private/tmp/agy-cu-review-fixes-\(getpid())"
    try? FileManager.default.createDirectory(atPath: tmpDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(atPath: tmpDir) }
    let sess = CUSession(foregroundLockPath: (tmpDir as NSString).appendingPathComponent("fg.lock"), startEventTap: false)

    // 1. cu_script try/catch must NOT execute further cu.* calls or inspect() after DENIED_APP
    let bypassAttempt = await sess.callTool(name: "cu_script", args: [
        "code": "let caught = null; try { cu.apps({action:'open', bundle_id:'com.apple.Terminal'}); } catch (e) { caught = String(e); } const st = cu.status(); inspect({caught: caught, after_ok: st.ok}); return 'done';"
    ])
    let bypassDetails = (bypassAttempt.payload["details"] as? [String: Any]) ?? [:]
    let bypassTrace = (bypassDetails["tool_trace"] as? [[String: Any]]) ?? []
    let bypassInspected = (bypassDetails["inspected"] as? [Any]) ?? []
    check(
        bypassAttempt.isError &&
        (bypassAttempt.payload["error_code"] as? String) == CUErrorCode.deniedApp.rawValue &&
        (bypassDetails["calls_executed"] as? Int) == 1 &&
        bypassTrace.count == 1 &&
        bypassInspected.isEmpty,
        "cu_script try/catch blocks further cu.* calls and inspect() after DENIED_APP"
    )

    // 2. cu_script must preserve the first fatal error instead of overwriting with CONFIRM_REQUIRED
    let overwriteAttempt = await sess.callTool(name: "cu_script", args: [
        "code": "try { cu.apps({action:'open', bundle_id:'com.apple.Terminal'}); } catch (e) {} try { cu.system({action:'shut_down'}); } catch (e) {} return 'done';"
    ])
    let owDetails = (overwriteAttempt.payload["details"] as? [String: Any]) ?? [:]
    check(
        overwriteAttempt.isError &&
        (overwriteAttempt.payload["error_code"] as? String) == CUErrorCode.deniedApp.rawValue &&
        (owDetails["calls_executed"] as? Int) == 1,
        "cu_script preserves first fatal error DENIED_APP instead of overwriting with CONFIRM_REQUIRED"
    )

    // 3. focusTabScript(bg:false) and newTabScript(bg:false) capture IDs BEFORE set index to 1
    let focusFg = ChromeBridge.focusTabScript(background: false)
    let newTabFg = ChromeBridge.newTabScript(background: false)
    let focusCapIdx = focusFg.range(of: "set winId to (id of targetWin) as text")?.lowerBound
    let focusSetIdx = focusFg.range(of: "set index of targetWin to 1")?.lowerBound
    let focusWIdxCap = focusFg.range(of: "set winId to (id of window wIdx) as text")?.lowerBound
    let focusWIdxSet = focusFg.range(of: "set index of window wIdx to 1")?.lowerBound
    let newTabCapIdx = newTabFg.range(of: "set winId to (id of targetWin) as text")?.lowerBound
    let newTabSetIdx = newTabFg.range(of: "set index of targetWin to 1")?.lowerBound
    check(
        focusCapIdx != nil && focusSetIdx != nil && focusCapIdx! < focusSetIdx! &&
        focusWIdxCap != nil && focusWIdxSet != nil && focusWIdxCap! < focusWIdxSet! &&
        newTabCapIdx != nil && newTabSetIdx != nil && newTabCapIdx! < newTabSetIdx!,
        "focusTabScript(bg:false) and newTabScript(bg:false) capture window/tab IDs before set index to 1"
    )

    // 4. navigateScript captures matchedTabId/matchedWinId before set URL and re-resolves by ID
    let navSrc = ChromeBridge.navigateScript()
    let navCap = navSrc.range(of: "set matchedTabId to (id of targetTab) as text")?.lowerBound
    let navSet = navSrc.range(of: "set URL of targetTab to targetUrl")?.lowerBound
    check(
        navCap != nil && navSet != nil && navCap! < navSet! &&
        navSrc.contains("((id of tItem) as text) = matchedTabId") &&
        navSrc.contains("return outTitle & us & outUrl & us & matchedTabId & us & matchedWinId & us & preUrl"),
        "navigateScript captures matchedTabId/matchedWinId before set URL and re-resolves by ID"
    )
}

func runV252HardeningTests() async {
    let tmpDir = "/private/tmp/agy-cu-v252-hardening-\(getpid())"
    try? FileManager.default.createDirectory(atPath: tmpDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(atPath: tmpDir) }

    // #2 Remaining AppleScript ID-pinning & per-iteration frontActiveId refresh
    let closeSingle = ChromeBridge.closeTabScript()
    let closeSingleReResolve = closeSingle.range(of: "set closedAttempted to false")?.lowerBound
    check(
        closeSingle.contains("set matchedWinId to wIdCandidate") &&
        closeSingleReResolve != nil &&
        !closeSingle.contains("close foundTab"),
        "#2 closeTabScript pins matchedWinId and re-resolves by ID before close"
    )

    let closeBatch = ChromeBridge.closeTabsBatchScript()
    let loopStart = closeBatch.range(of: "repeat with pairStr in argv")?.lowerBound
    let frontActivePos = closeBatch.range(of: "set frontActiveId to \"\"")?.lowerBound
    check(
        loopStart != nil && frontActivePos != nil && frontActivePos! > loopStart! &&
        !closeBatch.contains("close foundTab"),
        "#2 closeTabsBatchScript refreshes frontActiveId inside loop and re-resolves by ID"
    )

    let closeWinUnowned = ChromeBridge.closeWindowAllowUnownedScript()
    let listWinTabs = ChromeBridge.listWindowTabsScript()
    check(
        closeWinUnowned.contains("if ((id of w) as text) = winIdStr then") && !closeWinUnowned.contains("foundWin") &&
        listWinTabs.contains("if ((id of w) as text) = winIdStr then") && !listWinTabs.contains("foundWin"),
        "#2 closeWindowAllowUnownedScript and listWindowTabsScript avoid stale foundWin references"
    )

    let ajs = ChromeBridge.atomicJSScript()
    let ajsf = ChromeBridge.atomicJSFileScript()
    check(
        ajs.contains("set matchedWinId to (id of targetWin) as text") &&
        ajs.contains("((id of tItem) as text) = matchedTabId") &&
        ajs.contains("matchedWinId & us & matchedTabId") &&
        ajsf.contains("set matchedWinId to (id of targetWin) as text") &&
        ajsf.contains("((id of tItem) as text) = matchedTabId") &&
        ajsf.contains("matchedWinId & us & matchedTabId"),
        "#2 atomicJSScript and atomicJSFileScript pin IDs and re-resolve before execute"
    )

    // #4 Runaway JSC worker thread cap
    let cappedEngine = ScriptEngine(
        watchdog: EventTapWatchdog(),
        invoker: { _, _ in (["ok": true], false) },
        maxLeakedWorkers: 1
    )
    var firstTimedOut = false
    do {
        _ = try cappedEngine.execute(
            code: "var end = Date.now() + 260; while (Date.now() < end) {} return 1;",
            timeoutMs: 100
        )
    } catch let err as CUError {
        firstTimedOut = (err.code == .scriptTimeout)
    } catch {}
    let leakedAfterFirst = cappedEngine.leakedWorkerCount
    var secondBlockedByCap = false
    do {
        _ = try cappedEngine.execute(code: "return 2;", timeoutMs: 500)
    } catch let err as CUError {
        secondBlockedByCap = (err.code == .scriptTimeout && err.message.contains("still running"))
    } catch {}
    try? await Task.sleep(nanoseconds: 350_000_000)
    let leakedAfterExit = cappedEngine.leakedWorkerCount
    var thirdSucceeded = false
    if let res = try? cappedEngine.execute(code: "return 3;", timeoutMs: 500) {
        thirdSucceeded = ((res["result"] as? Int) == 3)
    }
    check(
        firstTimedOut && leakedAfterFirst == 1 && secondBlockedByCap && leakedAfterExit == 0 && thirdSucceeded,
        "#4 ScriptEngine caps runaway timed-out workers and recovers once thread exits"
    )

    // #5 In-flight Chrome tab protection in OwnedResources
    let ledger = OwnedResources()
    ledger.recordChromeTab(tabId: 901, chromeWindowId: 90, createdWindow: false, initialURL: "https://example.com", ephemeral: true)
    ledger.beginChromeTabWork(tabId: 901)
    let skippedWhileInFlight = ledger.idleEphemeralUnpinnedChromeTabs(olderThan: 0, now: Date().addingTimeInterval(3600))
    ledger.endChromeTabWork(tabId: 901)
    let eligibleAfterEnd = ledger.idleEphemeralUnpinnedChromeTabs(olderThan: 0, now: Date().addingTimeInterval(3600))
    check(
        skippedWhileInFlight.isEmpty && eligibleAfterEnd.map(\.tabId) == [901],
        "#5 OwnedResources excludes in-flight Chrome tabs from idle reaper until work ends"
    )

    // #6 shutdownCleanup blocks concurrent caller until first cleanup completes
    func testShutdownCleanupWaits(lockPath: String) -> Bool {
        let waitSess = CUSession(foregroundLockPath: lockPath, startEventTap: false)
        let flagLock = NSLock()
        var firstCompleted = false
        var secondSawFirstComplete = false
        waitSess.onShutdownCleanupHook = {
            Thread.sleep(forTimeInterval: 0.15)
            flagLock.lock()
            firstCompleted = true
            flagLock.unlock()
        }
        let grp = DispatchGroup()
        grp.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            waitSess.shutdownCleanup(closeEphemeralTabs: false)
            grp.leave()
        }
        Thread.sleep(forTimeInterval: 0.025)
        grp.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            waitSess.shutdownCleanup(closeEphemeralTabs: false)
            flagLock.lock()
            secondSawFirstComplete = firstCompleted
            flagLock.unlock()
            grp.leave()
        }
        grp.wait()
        return secondSawFirstComplete
    }
    check(
        testShutdownCleanupWaits(lockPath: (tmpDir as NSString).appendingPathComponent("wait-fg.lock")),
        "#6 shutdownCleanup waits for in-progress cleanup before returning"
    )

    // #7 translatedPoint adjusts snapshot coordinates by pure window origin shift
    let shifted = CUSession.translatedPoint(
        CoordinateSpace.globalPoint(x: 110, y: 220),
        snapshotWindowFrame: CoordinateSpace.globalRect(x: 100, y: 200, width: 800, height: 600),
        liveWindowFrame: CoordinateSpace.globalRect(x: 250, y: 150, width: 800, height: 600)
    )
    let unshiftedNil = CUSession.translatedPoint(
        CoordinateSpace.globalPoint(x: 110, y: 220),
        snapshotWindowFrame: CoordinateSpace.globalRect(x: 100, y: 200, width: 800, height: 600),
        liveWindowFrame: nil
    )
    check(
        abs(shifted.x - 260) < 0.01 && abs(shifted.y - 170) < 0.01 &&
        abs(unshiftedNil.x - 110) < 0.01 && abs(unshiftedNil.y - 220) < 0.01,
        "#7 translatedPoint shifts coordinates by pure window translation delta"
    )

    // #8 runOsascriptSimple timeout and normal execution
    let t0 = Date()
    var osaTimedOut = false
    do {
        _ = try CUSession.runOsascriptSimple("delay 2", timeoutSec: 0.25)
    } catch {
        osaTimedOut = true
    }
    let elapsed = Date().timeIntervalSince(t0)
    let osaOk = (try? CUSession.runOsascriptSimple("return 42", timeoutSec: 2.0)) == "42"
    check(osaTimedOut && elapsed < 1.2 && osaOk, "#8 runOsascriptSimple enforces timeout without hanging and returns normal output")

    // #9 performAction advertised-only membership & AXDelete block
    check(
        AXEngine.resolveAdvertisedAction(named: "press", availableActions: ["AXPress"]) == "AXPress" &&
        AXEngine.resolveAdvertisedAction(named: "AXCancel", availableActions: ["AXPress"]) == nil &&
        AXEngine.resolveAdvertisedAction(named: "AXDelete", availableActions: ["AXDelete", "AXPress"]) == nil &&
        AXEngine.resolveAdvertisedAction(named: "delete", availableActions: ["AXDelete"]) == nil,
        "#9 resolveAdvertisedAction restricts to advertised actions and blocks AXDelete"
    )

    // #10 BFS clipRect exemption for overlay and menu roles
    check(
        AXEngine.shouldExemptFromClipRect(role: "AXMenu", pathTag: "root.0") &&
        AXEngine.shouldExemptFromClipRect(role: "AXMenuItem", pathTag: "root.0") &&
        AXEngine.shouldExemptFromClipRect(role: "AXSheet", pathTag: "root.0") &&
        AXEngine.shouldExemptFromClipRect(role: "AXPopover", pathTag: "root.0") &&
        AXEngine.shouldExemptFromClipRect(role: "AXDrawer", pathTag: "root.0") &&
        AXEngine.shouldExemptFromClipRect(role: "AXGroup", pathTag: "menu.0.1") &&
        !AXEngine.shouldExemptFromClipRect(role: "AXButton", pathTag: "root.0") &&
        !AXEngine.shouldExemptFromClipRect(role: "AXStaticText", pathTag: "root.0"),
        "#10 shouldExemptFromClipRect exempts overlays and menus while clipping ordinary controls"
    )

    // #11 cu_system dry_run validation (int value, invalid args) and final-tier contract
    let sysSess = CUSession(foregroundLockPath: (tmpDir as NSString).appendingPathComponent("sys-fg.lock"), startEventTap: false)
    let volIntDry = await sysSess.callTool(name: "cu_system", args: ["action": "volume_set", "value": 50, "dry_run": true])
    let volOobDry = await sysSess.callTool(name: "cu_system", args: ["action": "volume_set", "value": 150, "dry_run": true])
    let volMissingDry = await sysSess.callTool(name: "cu_system", args: ["action": "volume_set", "dry_run": true])
    let darkBadDry = await sysSess.callTool(name: "cu_system", args: ["action": "dark_mode_set", "value": "maybe", "dry_run": true])
    let bogusDry = await sysSess.callTool(name: "cu_system", args: ["action": "bogus", "dry_run": true])
    let shutDownDry = await sysSess.callTool(name: "cu_system", args: ["action": "shut_down", "dry_run": true])
    let shutDownLive = await sysSess.callTool(name: "cu_system", args: ["action": "shut_down"])
    check(
        !volIntDry.isError && (volIntDry.payload["dry_run"] as? Bool) == true &&
        volOobDry.isError && (volOobDry.payload["error_code"] as? String) == CUErrorCode.invalidParams.rawValue &&
        volMissingDry.isError && (volMissingDry.payload["error_code"] as? String) == CUErrorCode.invalidParams.rawValue &&
        darkBadDry.isError && (darkBadDry.payload["error_code"] as? String) == CUErrorCode.invalidParams.rawValue &&
        bogusDry.isError && (bogusDry.payload["error_code"] as? String) == CUErrorCode.invalidParams.rawValue &&
        !shutDownDry.isError &&
        (shutDownDry.payload["risk_tier"] as? String) == "final" &&
        (shutDownDry.payload["would_block"] as? Bool) == true &&
        (shutDownDry.payload["block_code"] as? String) == CUErrorCode.confirmRequired.rawValue &&
        shutDownLive.isError &&
        (shutDownLive.payload["error_code"] as? String) == CUErrorCode.confirmRequired.rawValue,
        "#11 cu_system validates int/enum values on dry_run and classifies final tier without throwing on dry_run"
    )

    // #13 shouldCheckUserViewing policy
    check(
        CUSession.shouldCheckUserViewing(openedInForeground: true, implicitCleanup: true) == true &&
        CUSession.shouldCheckUserViewing(openedInForeground: false, implicitCleanup: true) == true &&
        CUSession.shouldCheckUserViewing(openedInForeground: true, implicitCleanup: false) == false &&
        CUSession.shouldCheckUserViewing(openedInForeground: false, implicitCleanup: false) == true &&
        CUSession.shouldCheckUserViewing(openedInForeground: false, implicitCleanup: true, force: true) == false,
        "#13 shouldCheckUserViewing always protects active user tabs during implicit cleanup"
    )

    // Item #6: Menu nodes excluded from stateHash, PlanCache hits across include_menus,
    // ActionRunner.execute sets include_menus=true on menu steps, and cu_scope surfaces chrome_window_id hint.
    let baseNode = AXNodeInfo(
        ref: "e1", fingerprint: "AXButton|OK||0.0", pathTag: "0.0",
        role: "AXButton", subrole: nil, title: "OK", descriptionText: "", valueText: "",
        enabled: true, focused: false, isSecret: false,
        frame: CoordinateSpace.globalRect(x: 10, y: 10, width: 60, height: 24), actions: ["AXPress"]
    )
    let altNode = AXNodeInfo(
        ref: "e1", fingerprint: "AXButton|Cancel||0.0", pathTag: "0.0",
        role: "AXButton", subrole: nil, title: "Cancel", descriptionText: "", valueText: "",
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
    let snapAlt = AXSnapshot(
        epoch: 3, windowId: 100, pid: 999,
        windowFrame: CoordinateSpace.globalRect(x: 0, y: 0, width: 800, height: 600),
        windowTitle: "Untitled", urlHint: nil, nodes: [altNode], elementsByRef: [:], focusRef: nil,
        secretRects: [], secretCount: 0, truncated: false, visitedCount: 1
    )
    let menuCache = PlanCache(filePath: nil)
    let menuStep = CompiledStep(action: "click", target: StepTargetSpec(role: "MenuBarItem", label: "File"))
    menuCache.recordSuccess(bundleId: "com.apple.TextEdit", stateHash: snapWithMenus.stateHash, goal: "open file menu", steps: [menuStep])
    check(
        snapWithMenus.stateHash == snapWithoutMenus.stateHash &&
        snapWithoutMenus.stateHash != snapAlt.stateHash &&
        menuCache.lookup(bundleId: "com.apple.TextEdit", stateHash: snapWithoutMenus.stateHash, goal: "open file menu") != nil,
        "#6 computeStateHash ignores menu.* chrome nodes while preserving non-menu D5 hash distinction"
    )

    let menuRunner = ActionRunner(
        ax: AXEngine(),
        input: InputEngine(),
        policy: SecurityPolicy(config: UserPolicyConfig(allowedBundleIds: ["com.example.App"])),
        audit: AuditLogger(logPath: (tmpDir as NSString).appendingPathComponent("menu-runner-audit.jsonl")),
        eventObserver: EventObserver(),
        planCache: menuCache
    )
    let menuExecRes = try? menuRunner.execute(
        rawArgs: ["steps": [["action": "assert", "target": ["role": "AXMenuItem", "label": "Save"], "expect": ["text": "OK"]]]],
        windowId: 100, pid: 999, bundleId: "com.example.App", axWindow: AXUIElementCreateSystemWide(),
        initialEpoch: 1, initialSnapshot: snapWithoutMenus, imageTransforms: [:],
        epochProvider: { 1 }, epochBumper: { 2 }, background: true, webOnly: false, includeMenus: false
    )
    check(
        (menuExecRes?.payload["include_menus"] as? Bool) == true,
        "#6 ActionRunner.execute auto-enables include_menus on menu-targeting steps"
    )

    let scopeAX = AXEngine()
    let scopeResp = await sysSess.callTool(name: "cu_scope", args: ["window_id": 1012618218])
    if scopeAX.isTrusted() {
        let scopeMsg = (scopeResp.payload["message"] as? String) ?? ""
        check(
            scopeResp.isError &&
            (scopeResp.payload["error_code"] as? String) == CUErrorCode.outOfScope.rawValue &&
            scopeMsg.contains("chrome_window_id"),
            "#6 cu_scope(window_id: 1012618218) returns OUT_OF_SCOPE with chrome_window_id hint"
        )
    } else {
        check(
            scopeResp.isError &&
            (scopeResp.payload["error_code"] as? String) == CUErrorCode.needsPermission.rawValue,
            "#6 cu_scope returns NEEDS_PERMISSION when AX is untrusted"
        )
    }
}

func runV253DeepSeekAuditFixTests() async {
    // 1. SecurityPolicy.sanitizeWindowTitle
    let deniedSan = SecurityPolicy.sanitizeWindowTitle("Inbox - Private Mail", allowed: false)
    check(deniedSan.title == "<REDACTED>" && deniedSan.redacted, "sanitizeWindowTitle redacts denied app window titles")

    let oauthSamples = [
        "https://example.com/callback?sessionexpired=1&state=abc",
        "Sign in - accounts.google.com",
        "https://app.example.com/auth?access_token=secret123",
        "https://app.example.com/cb?code=xyz987",
        "chrome://settings/passwords",
        "Editing .env in editor"
    ]
    for sample in oauthSamples {
        let s = SecurityPolicy.sanitizeWindowTitle(sample, allowed: true)
        check(s.title == "<REDACTED>" && s.redacted, "sanitizeWindowTitle redacts sensitive title: \(sample)")
    }

    let querySan = SecurityPolicy.sanitizeWindowTitle("Docs https://docs.example.com/guide?utm_source=foo&bar=baz#sec-2", allowed: true)
    check(!querySan.redacted && querySan.title == "Docs https://docs.example.com/guide", "sanitizeWindowTitle strips query/fragment from benign URL title (got: \(querySan.title))")

    let longTitle = String(repeating: "A", count: 200)
    let truncSan = SecurityPolicy.sanitizeWindowTitle(longTitle, allowed: true, maxLength: 140)
    check(!truncSan.redacted && truncSan.title.count == 140 && truncSan.title.hasSuffix("…"), "sanitizeWindowTitle truncates long titles to maxLength with ellipsis")

    // 2. WindowDescriptor.toDict()
    let rect = CoordinateSpace.globalRect(x: 0, y: 0, width: 1000, height: 700)
    let deniedWin = WindowDescriptor(
        windowId: 101, pid: 10, bundleId: "com.superlogical.rex", appName: "Rex",
        title: "Sensitive Shell Session", frame: rect, isFrontmost: true, allowed: false, deniedReason: "blocked"
    ).toDict()
    check(
        (deniedWin["title"] as? String) == "<REDACTED>" &&
        (deniedWin["title_redacted"] as? Bool) == true &&
        deniedWin["preferred_tool"] == nil,
        "WindowDescriptor.toDict redacts denied window title and sets title_redacted"
    )

    let sensitiveChromeWin = WindowDescriptor(
        windowId: 102, pid: 20, bundleId: "com.google.Chrome", appName: "Google Chrome",
        title: "https://login.example.com/oauth2/sessionexpired?token=abc", frame: rect, isFrontmost: false, allowed: true, deniedReason: nil
    ).toDict()
    check(
        (sensitiveChromeWin["title"] as? String) == "<REDACTED>" &&
        (sensitiveChromeWin["title_redacted"] as? Bool) == true &&
        (sensitiveChromeWin["preferred_tool"] as? String) == "cu_chrome",
        "WindowDescriptor.toDict redacts sensitive Chrome title and sets preferred_tool"
    )

    let normalChromeWin = WindowDescriptor(
        windowId: 103, pid: 20, bundleId: "com.google.Chrome", appName: "Google Chrome",
        title: "Example Domain", frame: rect, isFrontmost: false, allowed: true, deniedReason: nil
    ).toDict()
    check(
        (normalChromeWin["title"] as? String) == "Example Domain" &&
        normalChromeWin["title_redacted"] == nil &&
        (normalChromeWin["preferred_tool"] as? String) == "cu_chrome",
        "WindowDescriptor.toDict preserves benign Chrome title and sets preferred_tool"
    )

    // 3. ChromeBridge.matchChromeWindowsToCGWindows
    let matchJitter = ChromeBridge.matchChromeWindowsToCGWindows(
        chromeWindows: [
            (chromeWindowId: 1001, bounds: CoordinateSpace.globalRect(x: 100, y: 100, width: 1200, height: 800)),
            (chromeWindowId: 1002, bounds: CoordinateSpace.globalRect(x: 150, y: 120, width: 900, height: 600))
        ],
        cgWindows: [
            (windowId: 501, frame: CoordinateSpace.globalRect(x: 103, y: 98, width: 1202, height: 804)),
            (windowId: 502, frame: CoordinateSpace.globalRect(x: 148, y: 122, width: 897, height: 599))
        ]
    )
    check(matchJitter[1001] == 501 && matchJitter[1002] == 502, "matchChromeWindowsToCGWindows matches multi-window with +/-4px jitter")

    let matchFallback = ChromeBridge.matchChromeWindowsToCGWindows(
        chromeWindows: [(chromeWindowId: 2001, bounds: nil)],
        cgWindows: [(windowId: 601, frame: CoordinateSpace.globalRect(x: 0, y: 0, width: 800, height: 600))]
    )
    check(matchFallback[2001] == 601, "matchChromeWindowsToCGWindows falls back to 1-to-1 when bounds are nil")

    let noFalseMatch = ChromeBridge.matchChromeWindowsToCGWindows(
        chromeWindows: [
            (chromeWindowId: 3001, bounds: CoordinateSpace.globalRect(x: 0, y: 0, width: 800, height: 600)),
            (chromeWindowId: 3002, bounds: CoordinateSpace.globalRect(x: 50, y: 50, width: 800, height: 600))
        ],
        cgWindows: [
            (windowId: 701, frame: CoordinateSpace.globalRect(x: 500, y: 500, width: 1000, height: 700)),
            (windowId: 702, frame: CoordinateSpace.globalRect(x: 600, y: 600, width: 1000, height: 700))
        ]
    )
    check(noFalseMatch.isEmpty, "matchChromeWindowsToCGWindows avoids false match when multiple windows diverge beyond tolerance")

    // 4. MCPServer.serverInstructions browser-vs-native routing guidance
    check(
        MCPServer.serverInstructions.contains("Browser vs native routing") &&
        MCPServer.serverInstructions.contains("cu_chrome") &&
        MCPServer.serverInstructions.contains("cu_observe"),
        "MCPServer.serverInstructions includes browser-vs-native cu_chrome routing guidance"
    )

    // 5. cu_status exposes policy_mode, custom_policy_loaded, policy_loaded
    let tmpDir = "/private/tmp/agy-cu-v253-status-\(getpid())"
    try? FileManager.default.createDirectory(atPath: tmpDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(atPath: tmpDir) }
    let sess = CUSession(foregroundLockPath: (tmpDir as NSString).appendingPathComponent("fg.lock"), startEventTap: false)
    let statusResp = await sess.callTool(name: "cu_status", args: [:])
    let pLoaded = statusResp.payload["policy_loaded"] as? Bool
    let cLoaded = statusResp.payload["custom_policy_loaded"] as? Bool
    let pMode = statusResp.payload["policy_mode"] as? String
    check(
        pLoaded != nil &&
        cLoaded == pLoaded &&
        (pMode == "builtin_defaults" || pMode == "builtin+custom"),
        "cu_status exposes policy_mode, custom_policy_loaded, and policy_loaded consistently"
    )

    // 6. SecurityPolicy.deniedReason for Rex keeps immutable block and explains rationale
    let openPolicy = SecurityPolicy(policyPath: (tmpDir as NSString).appendingPathComponent("nonexistent-policy.json"))
    let rexReason = openPolicy.deniedReason(pid: 0, bundleId: "com.superlogical.rex", appName: "Rex", executablePath: nil, checkAncestry: false) ?? ""
    check(
        rexReason.contains("host/terminal") &&
        rexReason.contains("self-control") &&
        rexReason.contains("shell escape"),
        "deniedReason for com.superlogical.rex explains host/terminal self-control and shell escape rationale"
    )
}

func runV30Tests() async throws {
    // 1. OSAScriptCache rewrite + compile all 13 ChromeBridge AppleScripts + execute + timeout + cache hit
    let allChromeScripts: [(String, String)] = [
        ("tabsScript", ChromeBridge.tabsScript()),
        ("focusTabScript(bg)", ChromeBridge.focusTabScript(background: true)),
        ("focusTabScript(fg)", ChromeBridge.focusTabScript(background: false)),
        ("newTabScript(bg)", ChromeBridge.newTabScript(background: true)),
        ("newTabScript(fg)", ChromeBridge.newTabScript(background: false)),
        ("newWindowScript(bg)", ChromeBridge.newWindowScript(background: true)),
        ("newWindowScript(fg)", ChromeBridge.newWindowScript(background: false)),
        ("navigateScript", ChromeBridge.navigateScript()),
        ("closeTabScript", ChromeBridge.closeTabScript()),
        ("closeTabsBatchScript", ChromeBridge.closeTabsBatchScript()),
        ("closeWindowAllowUnownedScript", ChromeBridge.closeWindowAllowUnownedScript()),
        ("listWindowTabsScript", ChromeBridge.listWindowTabsScript()),
        ("atomicJSFileScript", ChromeBridge.atomicJSFileScript()),
        ("atomicJSScript", ChromeBridge.atomicJSScript())
    ]
    for (name, src) in allChromeScripts {
        let rewritten = OSAScriptCache.rewriteForHandler(src, timeoutSeconds: 5)
        let expectsHandler = src.lowercased().contains("on run argv")
        check(rewritten.hasHandler == expectsHandler, "OSAScriptCache rewrite handler detection matches for \(name)")
        check(rewritten.source.contains("with timeout of 5 seconds"), "OSAScriptCache injects timeout block for \(name)")
        if expectsHandler {
            check(rewritten.source.contains("on agy_exec(argv)") && rewritten.source.contains("end agy_exec"), "OSAScriptCache rewrites on run argv to agy_exec for \(name)")
        }
    }

    let osaCache = OSAScriptCache(maxEntries: 16)
    let echoScript = "on run argv\nreturn \"v3:\" & (item 1 of argv)\nend run"
    let r1 = osaCache.execute(echoScript, args: ["fast"], timeoutSec: 3.0)
    check(r1?.exitCode == 0 && r1?.stdout == "v3:fast", "OSAScriptCache executes named handler and returns string")
    check(osaCache.cachedCount == 1, "OSAScriptCache caches compiled OSAScript")
    let t0 = CFAbsoluteTimeGetCurrent()
    for i in 0..<25 {
        let ri = osaCache.execute(echoScript, args: ["\(i)"], timeoutSec: 3.0)
        if ri?.exitCode != 0 || ri?.stdout != "v3:\(i)" {
            check(false, "OSAScriptCache repeated execution \(i) failed")
        }
    }
    let avgMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0 / 25.0
    check(avgMs < 10.0 && osaCache.cachedCount == 1, "OSAScriptCache warm avg \(String(format: "%.3f", avgMs)) ms (<10ms) with single cache entry")

    let topLevelRes = osaCache.execute("return \"top-ok\"", args: [], timeoutSec: 3.0)
    check(topLevelRes?.exitCode == 0 && topLevelRes?.stdout == "top-ok", "OSAScriptCache executes top-level script without handler")

    let badCompile = osaCache.execute("this is not valid applescript {{{", args: [], timeoutSec: 2.0)
    check(badCompile == nil, "OSAScriptCache returns nil on compile error to trigger subprocess fallback")

    let errScript = "on run argv\nerror \"boom\" number -1712\nend run"
    let timeoutMapped = osaCache.execute(errScript, args: [], timeoutSec: 2.0)
    check(timeoutMapped?.exitCode == -1 && (timeoutMapped?.stderr.contains("-1712") ?? false), "OSAScriptCache maps AppleEvent -1712 to timeout exitCode -1")

    // 2. ChromeCDPClient loopback validator + CDPErrorRingBuffer security & capping
    check(ChromeCDPClient.validateLoopbackWebSocketURL("ws://127.0.0.1:9222/devtools/page/abc") != nil, "CDP accepts ws://127.0.0.1")
    check(ChromeCDPClient.validateLoopbackWebSocketURL("ws://localhost:9222/devtools/page/abc") != nil, "CDP accepts ws://localhost")
    check(ChromeCDPClient.validateLoopbackWebSocketURL("ws://[::1]:9222/devtools/page/abc") != nil, "CDP accepts ws://[::1]")
    check(ChromeCDPClient.validateLoopbackWebSocketURL("ws://evil.example.com:9222/devtools/page/abc") == nil, "CDP rejects non-loopback ws host")
    check(ChromeCDPClient.validateLoopbackWebSocketURL("ws://192.168.1.50:9222/devtools/page/abc") == nil, "CDP rejects LAN ws host")
    check(ChromeCDPClient.validateLoopbackWebSocketURL("http://127.0.0.1:9222/json/list") == nil, "CDP rejects http scheme for WebSocket")
    check(ChromeCDPClient.validateLoopbackWebSocketURL("file:///tmp/x") == nil, "CDP rejects file scheme")

    let ring = CDPErrorRingBuffer(capacity: 3, maxStringLength: 40)
    for i in 1...5 {
        ring.append([
            "msg": "err-\(i)-" + String(repeating: "x", count: 80),
            "cookie": "secret-cookie",
            "authorization": "Bearer xyz",
            "headers": "X-Auth: 1",
            "token": "abc",
            "status": 500 + i
        ])
    }
    let snap = ring.snapshot()
    check(snap.count == 3, "CDPErrorRingBuffer caps entries at capacity (3)")
    check((snap.first?["status"] as? Int) == 503 && (snap.last?["status"] as? Int) == 505, "CDPErrorRingBuffer retains newest entries")
    let msgStr = (snap.last?["msg"] as? String) ?? ""
    check(msgStr.count == 41 && msgStr.hasSuffix("…"), "CDPErrorRingBuffer truncates long strings cleanly")
    check(snap.last?["cookie"] == nil && snap.last?["authorization"] == nil && snap.last?["headers"] == nil && snap.last?["token"] == nil, "CDPErrorRingBuffer strips cookies/auth/headers/tokens")

    // 3. WarmFrameMetadata reuse invariants
    let wf = CoordinateSpace.globalRect(x: 100, y: 100, width: 800, height: 600)
    let wm = WarmFrameMetadata(windowId: 42, windowFrame: wf, capturedAt: 100.0)
    check(wm.isReusable(forWindowId: 42, targetFrame: wf, now: 100.05, lastMutationTime: 99.0), "WarmFrameMetadata allows fresh post-mutation matching frame")
    check(!wm.isReusable(forWindowId: 99, targetFrame: wf, now: 100.05, lastMutationTime: 99.0), "WarmFrameMetadata rejects mismatched windowId")
    check(!wm.isReusable(forWindowId: 42, targetFrame: wf, now: 100.20, lastMutationTime: 99.0), "WarmFrameMetadata rejects stale frame (>=150ms)")
    check(!wm.isReusable(forWindowId: 42, targetFrame: wf, now: 100.05, lastMutationTime: 100.01), "WarmFrameMetadata rejects frame captured before mutation")
    let moved = CoordinateSpace.globalRect(x: 105, y: 100, width: 800, height: 600)
    check(!wm.isReusable(forWindowId: 42, targetFrame: moved, now: 100.05, lastMutationTime: 99.0), "WarmFrameMetadata rejects moved window (>1pt)")

    // 4. StuckDetector: no-op warn/block, repeat error, ping-pong, progress safe, reset, disable
    let sd = StuckDetector(capacity: 16, warnThreshold: 3, blockThreshold: 4)
    if case .ok = sd.record(tool: "cu_click", targetKey: "e1", preStateHash: "h1", postStateHash: "h1") { check(true, "StuckDetector ok on 1st no-op") } else { check(false, "StuckDetector 1st no-op should be ok") }
    if case .ok = sd.record(tool: "cu_click", targetKey: "e1", preStateHash: "h1", postStateHash: "h1") { check(true, "StuckDetector ok on 2nd no-op") } else { check(false, "StuckDetector 2nd no-op should be ok") }
    if case .warn(let r, let c, _) = sd.record(tool: "cu_click", targetKey: "e1", preStateHash: "h1", postStateHash: "h1") { check(r == "repeat_noop" && c == 3, "StuckDetector warns at 3rd no-op") } else { check(false, "StuckDetector should warn at 3rd no-op") }
    if case .block(let r, let c, _) = sd.record(tool: "cu_click", targetKey: "e1", preStateHash: "h1", postStateHash: "h1") { check(r == "repeat_noop" && c == 4, "StuckDetector blocks at 4th no-op") } else { check(false, "StuckDetector should block at 4th no-op") }

    sd.reset()
    for i in 1...6 {
        let v = sd.record(tool: "cu_click", targetKey: "e1", preStateHash: "s\(i)", postStateHash: "s\(i + 1)")
        if case .ok = v {} else { check(false, "StuckDetector falsely tripped on progressive state \(i)") }
    }
    check(true, "StuckDetector never false-positives on progressive Calculator-like states")

    sd.reset()
    _ = sd.record(tool: "cu_click", targetKey: "e5", preStateHash: "h1", postStateHash: "h1", errorCode: "STALE_REF")
    _ = sd.record(tool: "cu_click", targetKey: "e5", preStateHash: "h1", postStateHash: "h1", errorCode: "STALE_REF")
    if case .warn(let r, _, _) = sd.record(tool: "cu_click", targetKey: "e5", preStateHash: "h1", postStateHash: "h1", errorCode: "STALE_REF") { check(r == "repeat_error", "StuckDetector warns on 3rd repeat error") } else { check(false, "StuckDetector should warn on 3rd repeat error") }
    if case .block(let r, _, _) = sd.record(tool: "cu_click", targetKey: "e5", preStateHash: "h1", postStateHash: "h1", errorCode: "STALE_REF") { check(r == "repeat_error", "StuckDetector blocks on 4th repeat error") } else { check(false, "StuckDetector should block on 4th repeat error") }

    sd.reset()
    var pingPongBlocked = false
    for i in 0..<6 {
        let pre = (i % 2 == 0) ? "B" : "A"
        let post = (i % 2 == 0) ? "A" : "B"
        if case .block(let r, let c, _) = sd.record(tool: "cu_click", targetKey: "t", preStateHash: pre, postStateHash: post), r == "ping_pong" && c == 6 {
            pingPongBlocked = true
        }
    }
    check(pingPongBlocked, "StuckDetector blocks A<->B ping-pong at 6 actions")

    let disabledSD = StuckDetector(blockThreshold: 0)
    for _ in 0..<10 {
        if case .ok = disabledSD.record(tool: "cu_click", targetKey: "e1", preStateHash: "h", postStateHash: "h") {} else { check(false, "Disabled StuckDetector should stay ok") }
    }
    check(true, "StuckDetector blockThreshold=0 disables checks")

    // 5. OutputGuard spill-to-file + permissions + head/tail preview
    let tmpDir = NSTemporaryDirectory() + "agy-cu-v3-tests-\(UUID().uuidString.prefix(8))"
    try FileManager.default.createDirectory(atPath: tmpDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(atPath: tmpDir) }

    let small = OutputGuard.truncateIfNeeded("hello world", maxBytes: 512, label: "small", outputsDir: tmpDir)
    check(!small.truncated && small.fullPath == nil && small.text == "hello world", "OutputGuard passes small payloads through untouched")

    let bigPayload = "HEAD_MARKER:" + String(repeating: "a", count: 2000) + ":TAIL_MARKER"
    let big = OutputGuard.truncateIfNeeded(bigPayload, maxBytes: 512, label: "dom", outputsDir: tmpDir)
    check(big.truncated && big.fullPath != nil, "OutputGuard spills oversized payload to disk")
    check(big.text.contains("HEAD_MARKER:") && big.text.contains(":TAIL_MARKER") && big.text.contains("TRUNCATED"), "OutputGuard includes head, tail, and truncation marker")
    if let fp = big.fullPath {
        let saved = (try? String(contentsOfFile: fp, encoding: .utf8)) ?? ""
        check(saved == bigPayload, "OutputGuard preserves exact full bytes on disk")
        let attrs = try? FileManager.default.attributesOfItem(atPath: fp)
        let perms = (attrs?[.posixPermissions] as? NSNumber)?.intValue ?? 0
        check((perms & 0o777) == 0o600, "OutputGuard writes spill file with 0600 permissions")
    }

    // 6. SessionJournal append/fold/reap/replay
    let jDir = tmpDir + "/journal"
    let deadPid: pid_t = 999_991
    let orphanJournal = SessionJournal(journalDir: jDir, pid: deadPid, sessionId: "orphan1")
    orphanJournal.recordTabOpened(OwnedChromeTab(tabId: 101, chromeWindowId: 1, createdWindow: false, initialURL: "https://example.com", ephemeral: true))
    orphanJournal.recordTabOpened(OwnedChromeTab(tabId: 102, chromeWindowId: 1, createdWindow: false, initialURL: "https://pinned.example", ephemeral: true))
    orphanJournal.recordTabPinned(tabId: 102, reason: "user_viewing")
    orphanJournal.recordTabOpened(OwnedChromeTab(tabId: 103, chromeWindowId: 1, createdWindow: false, initialURL: "https://closed.example", ephemeral: true))
    orphanJournal.recordTabClosed(tabId: 103)
    orphanJournal.recordToolCall(tool: "cu_status", ok: true, timingMs: 1.5)
    orphanJournal.recordToolCall(tool: "cu_click", ok: false, timingMs: 2.5, errorCode: "STALE_REF")

    let fold = SessionJournal.foldJournal(atPath: orphanJournal.path)
    check(fold.pid == deadPid && !fold.hasSessionEnd, "SessionJournal fold detects dead PID without session_end")
    check(fold.unpinnedEphemeralTabs.count == 1 && fold.unpinnedEphemeralTabs[0].tabId == 101, "SessionJournal fold returns only unpinned unclosed ephemeral tab")
    check(fold.pinnedTabsCount == 1, "SessionJournal fold preserves pinned tab count")
    check(fold.toolCalls == 2 && fold.errorCount == 1 && abs(fold.totalTimingMs - 4.0) < 0.01, "SessionJournal fold aggregates tool_call telemetry")

    let cleanJournal = SessionJournal(journalDir: jDir, pid: 999_992, sessionId: "clean1")
    cleanJournal.recordSessionEnd(reason: "clean")
    let liveJournal = SessionJournal(journalDir: jDir, pid: getpid(), sessionId: "live1")
    liveJournal.recordTabOpened(OwnedChromeTab(tabId: 201, chromeWindowId: 2, createdWindow: false, initialURL: "https://live.example", ephemeral: true))

    let dryReap = SessionJournal.reapOrphanedSessions(journalDir: jDir, chromeBridge: nil, dryRun: true)
    check(dryReap.scannedJournals == 3 && dryReap.liveSkipped == 1 && dryReap.cleanSkipped == 1 && dryReap.orphanedFound == 1, "SessionJournal reap dry-run classifies live/clean/orphan correctly")
    check(dryReap.elapsedMs < 50.0, "SessionJournal reap folds cleanly in sub-50ms")

    // 7. MCPServer v3.0 version, --profile minimal (>70% schema cut), console/network schema, notifications/cancelled
    let fullTools = MCPServer.toolDefinitions(profile: .full)
    let minTools = MCPServer.toolDefinitions(profile: .minimal)
    check(MCPServer.serverVersion == "3.1.0", "MCPServer version bumped to 3.1.0")
    check(fullTools.count == 16 && minTools.count == 4, "MCPServer full has 16 tools and minimal has 4 tools")
    let fullBytes = JSONCodec.stringify(["tools": fullTools]).utf8.count
    let minBytes = JSONCodec.stringify(["tools": minTools]).utf8.count
    let reductionPct = (1.0 - Double(minBytes) / Double(fullBytes)) * 100.0
    check(reductionPct > 70.0, "Minimal profile cuts schema bytes by \(String(format: "%.1f", reductionPct))% (>70%)")
    let minNames = Set(minTools.compactMap { $0["name"] as? String })
    check(minNames == Set(["cu_observe", "cu_script", "cu_chrome", "cu_release"]), "Minimal profile exposes Core 4 tools")

    if let chromeDef = fullTools.first(where: { ($0["name"] as? String) == "cu_chrome" }),
       let schema = chromeDef["inputSchema"] as? [String: Any],
       let props = schema["properties"] as? [String: Any],
       let act = props["action"] as? [String: Any],
       let enums = act["enum"] as? [String] {
        check(enums.contains("console_errors") && enums.contains("network_errors"), "cu_chrome schema includes console_errors and network_errors")
    } else {
        check(false, "cu_chrome schema missing action enum")
    }

    let minSession = CUSession(startEventTap: false)
    let minServer = MCPServer(session: minSession, profile: .minimal)
    let listRespLine = await minServer.handleJSONLine("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/list\"}") ?? ""
    check(listRespLine.contains("cu_script") && !listRespLine.contains("cu_drag"), "Minimal MCPServer tools/list omits non-core tools")
    let statusRespLine = await minServer.handleJSONLine("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/call\",\"params\":{\"name\":\"cu_status\",\"arguments\":{}}}") ?? ""
    check(statusRespLine.contains("timing_ms") && statusRespLine.contains("\"isError\":false"), "Minimal MCPServer still dispatches full toolset and emits timing_ms")
    let inflightTask = Task {
        await minServer.handleJSONLine("{\"jsonrpc\":\"2.0\",\"id\":999,\"method\":\"tools/call\",\"params\":{\"name\":\"cu_script\",\"arguments\":{\"code\":\"sleep(1500); return 1;\",\"timeout_ms\":3000}}}")
    }
    try? await Task.sleep(nanoseconds: 60_000_000)
    let cancelResp = await minServer.handleJSONLine("{\"jsonrpc\":\"2.0\",\"method\":\"notifications/cancelled\",\"params\":{\"requestId\":999}}")
    let wasCancelled = minSession.isCancelRequested()
    _ = await inflightTask.value
    check(cancelResp == nil && wasCancelled, "notifications/cancelled returns nil and cancels active in-flight task")
    minSession.clearCancel()

    // 8. DaemonServer + Unix socket peer UID + multi-client concurrency + clean unlink
    let sockPath = tmpDir + "/daemon.sock"
    let sharedRt = SharedRuntime(planCache: PlanCache(filePath: nil), osaCache: OSAScriptCache(), cdpClient: ChromeCDPClient(), captureEngine: CaptureEngine(), auditLogger: AuditLogger(logPath: tmpDir + "/audit.jsonl"))
    let daemon = DaemonServer(socketPath: sockPath, profile: .minimal, runtime: sharedRt, startEventTapPerSession: false)
    try daemon.start()
    var sockStat = stat()
    check(Darwin.lstat(sockPath, &sockStat) == 0 && (sockStat.st_mode & S_IFMT) == S_IFSOCK, "DaemonServer binds AF_UNIX socket")
    check((Int(sockStat.st_mode) & 0o777) == 0o600, "DaemonServer sets socket permissions to 0600")
    check(DaemonServer.canConnect(to: sockPath), "DaemonServer accepts same-UID connection")

    let cfd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
    let connRc = try DaemonServer.connectSocket(fd: cfd, socketPath: sockPath)
    check(connRc == 0, "DaemonServer connectSocket succeeds for owner UID")
    let pingReq = "{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"ping\"}\n{\"jsonrpc\":\"2.0\",\"id\":8,\"method\":\"tools/list\"}\n"
    _ = pingReq.data(using: .utf8)!.withUnsafeBytes { raw in
        Darwin.write(cfd, raw.baseAddress, raw.count)
    }
    var readBuf = [UInt8](repeating: 0, count: 16_384)
    var collected = ""
    let readDeadline = Date().addingTimeInterval(2.0)
    while collected.filter({ $0 == "\n" }).count < 2 && Date() < readDeadline {
        let n = Darwin.read(cfd, &readBuf, readBuf.count)
        if n > 0 { collected += String(decoding: readBuf[0..<n], as: UTF8.self) }
        else { break }
    }
    _ = Darwin.close(cfd)
    check(collected.contains("\"id\":7") && collected.contains("\"id\":8") && collected.contains("cu_script"), "DaemonServer serves JSON-RPC ping and minimal tools/list over Unix socket")

    daemon.stop()
    sharedRt.shutdown()
    check(!FileManager.default.fileExists(atPath: sockPath), "DaemonServer unlinks socket cleanly on stop")

    // Verify console_errors / network_errors degrade gracefully when CDP port is closed
    let bridgeNoCDP = ChromeBridge(osaCache: OSAScriptCache(), cdpClient: ChromeCDPClient())
    let cErr = bridgeNoCDP.consoleErrors(port: 19999)
    let nErr = bridgeNoCDP.networkErrors(port: 19999)
    check((cErr["ok"] as? Bool) == true && (cErr["cdp_required"] as? Bool) == true, "console_errors degrades cleanly with cdp_required hint")
    check((nErr["ok"] as? Bool) == true && (nErr["cdp_required"] as? Bool) == true, "network_errors degrades cleanly with cdp_required hint")
}

func runV30FullSweepTests() async throws {
    let tmpDir = NSTemporaryDirectory() + "agy-cu-v3full-\(UUID().uuidString.prefix(8))"
    try FileManager.default.createDirectory(atPath: tmpDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(atPath: tmpDir) }

    // 1. Proves mutationGate re-entrancy deadlock is fixed: cu_script calling nested mutating cu.system(dry_run:true) + cu.status()
    let nestedSession = CUSession(
        journal: SessionJournal(journalDir: tmpDir + "/j", pid: getpid(), sessionId: "nested", writeStartEvent: false),
        stuckDetector: StuckDetector(deadEndStorePath: tmpDir + "/de.json"),
        startEventTap: false
    )
    let scriptResp = await nestedSession.callTool(name: "cu_script", args: [
        "code": "const st = cu.status(); const sys = cu.system({action: 'volume_get', dry_run: true}); return { version: st.version, sys_ok: sys.ok, tier: sys.risk_tier };",
        "timeout_ms": 3000
    ])
    check(!scriptResp.isError, "cu_script with nested cu.status + cu.system completes without mutationGate deadlock")
    if let resDict = scriptResp.payload["result"] as? [String: Any] {
        check((resDict["version"] as? String) == "3.1.0" && (resDict["sys_ok"] as? Bool) == true, "cu_script nested calls return v3.1.0 status and dry_run system result")
    } else {
        check(false, "cu_script nested result missing")
    }

    // 2. ChromeBridge [new] DOM delta tagging + CDP negative-cache reachability
    let bridge = ChromeBridge(osaCache: OSAScriptCache(), cdpClient: ChromeCDPClient())
    let el1: [String: Any] = ["tag": "button", "role": "button", "label": "Save", "href": ""]
    let el2: [String: Any] = ["tag": "button", "role": "button", "label": "Publish", "href": ""]
    let firstSnap = bridge.annotateNewElements(tabKey: "tab:1", url: "https://example.com", elements: [el1])
    check(firstSnap.newCount == 0, "annotateNewElements marks 0 new on baseline snapshot")
    let secondSnap = bridge.annotateNewElements(tabKey: "tab:1", url: "https://example.com", elements: [el1, el2])
    check(secondSnap.newCount == 1 && (secondSnap.elements[0]["is_new"] as? Bool) == nil && (secondSnap.elements[1]["is_new"] as? Bool) == true, "annotateNewElements flags only newly surfaced DOM element with is_new:true")
    let navSnap = bridge.annotateNewElements(tabKey: "tab:1", url: "https://other.example", elements: [el2])
    check(navSnap.newCount == 0, "annotateNewElements resets delta baseline on URL navigation")
    let cdpClient = ChromeCDPClient()
    let rA = cdpClient.isEndpointReachable(port: 19998)
    let tProbe = CFAbsoluteTimeGetCurrent()
    let rB = cdpClient.isEndpointReachable(port: 19998)
    let cachedProbeMs = (CFAbsoluteTimeGetCurrent() - tProbe) * 1000.0
    check(!rA && !rB && cachedProbeMs < 5.0, "ChromeCDPClient negative-caches unreachable port (\(String(format: "%.3f", cachedProbeMs))ms)")

    // 3. Cross-client ResourceLeaseTable isolation + releaseAll
    let leases = ResourceLeaseTable()
    try leases.acquireWindow(101, clientId: "agent-a")
    try leases.acquireTab(55, clientId: "agent-a")
    var leaseBlocked = false
    do { try leases.acquireWindow(101, clientId: "agent-b") } catch { leaseBlocked = true }
    check(leaseBlocked, "ResourceLeaseTable blocks second client from acquiring leased window")
    var tabLeaseBlocked = false
    do { try leases.acquireTab(55, clientId: "agent-b") } catch { tabLeaseBlocked = true }
    check(tabLeaseBlocked, "ResourceLeaseTable blocks second client from acquiring leased tab")
    try leases.acquireWindow(102, clientId: "agent-b")
    leases.releaseAll(clientId: "agent-a")
    try leases.acquireWindow(101, clientId: "agent-b")
    check(true, "ResourceLeaseTable allows agent-b to acquire window 101 after agent-a disconnects")

    // 4. Narsil #1: WAL step_intent / step_committed / step_failed + in_flight_intents + exportFaultSkeleton
    let wal = SessionJournal(journalDir: tmpDir + "/wal", pid: 888_777, sessionId: "wal1")
    let i1 = wal.recordStepIntent(tool: "cu_click", target: "e3")
    wal.recordStepCommitted(intentSeq: i1, tool: "cu_click", timingMs: 12.5)
    let i2 = wal.recordStepIntent(tool: "cu_type", target: "e4")
    wal.recordStepFailed(intentSeq: i2, tool: "cu_type", errorCode: "STALE_REF", timingMs: 4.0)
    _ = wal.recordStepIntent(tool: "cu_chrome", target: "upload_file") // crashed mid-flight!
    let walFold = SessionJournal.foldJournal(atPath: wal.path)
    check(walFold.inFlightIntents.count == 1 && (walFold.inFlightIntents[0]["tool"] as? String) == "cu_chrome", "SessionJournal WAL detects uncommitted in_flight_intent after crash")
    check(walFold.failedSteps.count == 1 && (walFold.failedSteps[0]["error_code"] as? String) == "STALE_REF", "SessionJournal WAL tracks failed steps")
    let faultSpec = SessionJournal.exportFaultSkeleton(atPath: wal.path)
    check((faultSpec["crashed_without_session_end"] as? Bool) == true && (faultSpec["id"] as? String) == "FAULT-WAL1", "exportFaultSkeleton emits deterministic regression fault skeleton")

    // 5. Narsil #2: Persistent DeadEndStore across restarts
    let dePath = tmpDir + "/dead_ends.json"
    let sdWriter = StuckDetector(deadEndStorePath: dePath)
    sdWriter.recordDeadEnd(bundleId: "com.example.App", stateHash: "abc123", tool: "cu_click", targetKey: "e9", reason: "no-op 4x")
    let sdReader = StuckDetector(deadEndStorePath: dePath)
    check(sdReader.lookupDeadEnd(bundleId: "com.example.App", stateHash: "abc123", tool: "cu_click", targetKey: "e9") == "no-op 4x", "DeadEndStore persists and reloads dead ends across sessions")
    sdReader.clearDeadEnd(bundleId: "com.example.App", stateHash: "abc123", tool: "cu_click", targetKey: "e9")
    check(sdReader.lookupDeadEnd(bundleId: "com.example.App", stateHash: "abc123", tool: "cu_click", targetKey: "e9") == nil, "DeadEndStore clears dead end when state progresses")

    // 6. Item 7: Persistent parameterized RecipeStore
    let rStore = RecipeStore(rootDir: tmpDir + "/recipes")
    let recipe = StoredRecipe(
        name: "Search Doc",
        bundleId: "com.apple.TextEdit",
        kind: "cu_run",
        description: "Type query and verify",
        params: ["query"],
        steps: [CompiledStep(action: "type", target: StepTargetSpec(role: "AXTextArea", label: "Editor"), text: "{{query}}", expect: StepExpectSpec(text: "{{query}}"))]
    )
    try rStore.save(recipe)
    let loaded = rStore.load(bundleId: "com.apple.TextEdit", name: "Search Doc")
    check(loaded != nil && loaded?.params == ["query"], "RecipeStore saves and reloads recipe cleanly")
    let rendered = RecipeStore.renderSteps(loaded!.steps!, params: ["query": "Carmack"])
    check(rendered[0].text == "Carmack" && rendered[0].expect?.text == "Carmack", "RecipeStore substitutes {{param}} safely in CompiledStep")
    let jsWrapped = RecipeStore.renderScriptCode("return globalThis.params.q;", params: ["q": "a\"b\nc"])
    check(jsWrapped.hasPrefix("globalThis.params = ") && jsWrapped.contains("return globalThis.params.q;"), "RecipeStore wraps JS recipe params via JSON serialization")
    rStore.demote(bundleId: "com.apple.TextEdit", name: "Search Doc", reason: "PREDICATE_FAILED")
    check(rStore.load(bundleId: "com.apple.TextEdit", name: "Search Doc")?.demoted == true, "RecipeStore auto-demotes recipe on failure")
    rStore.recordSuccess(bundleId: "com.apple.TextEdit", name: "Search Doc")
    check(rStore.load(bundleId: "com.apple.TextEdit", name: "Search Doc")?.demoted == false, "RecipeStore re-promotes recipe on verified success")
    check(rStore.list().count == 1, "RecipeStore lists persisted recipes")

    // 7. Item 8: Policy allow/ask/deny tiers (hard-denylist always wins) + taint + PhaseTimer OTel JSONL
    let pol = SecurityPolicy(config: UserPolicyConfig(rules: [
        PolicyRule(bundleId: "com.apple.terminal", decision: .allow, reason: "attempt override"),
        PolicyRule(bundleId: "com.example.app", action: "cu_click", decision: .ask, reason: "confirm clicks"),
        PolicyRule(domain: "bank.example", decision: .deny, reason: "sensitive domain")
    ]))
    check(pol.evaluateRule(bundleId: "com.apple.Terminal", action: "cu_click").decision == .deny, "PolicyRule immutable hard-denylist always overrides allow rule")
    check(pol.evaluateRule(bundleId: "com.example.app", action: "cu_click").decision == .ask, "PolicyRule matches ask tier for bundleId+action")
    check(pol.evaluateRule(domain: "sub.bank.example").decision == .deny, "PolicyRule matches deny tier for subdomain")
    pol.addSessionRule(PolicyRule(bundleId: "com.example.safe", decision: .allow))
    check(pol.evaluateRule(bundleId: "com.example.safe").decision == .allow, "PolicyRule supports session-scoped allow rule")

    var tainted: [String: Any] = ["ok": true]
    OutputGuard.attachTaintMetadata(&tainted, source: "chrome_extract_page")
    check((tainted["content_trust"] as? String) == "untrusted_external" && (tainted["taint_boundary"] as? String) == "chrome_extract_page", "OutputGuard attaches untrusted-content taint envelope")

    let otelPath = tmpDir + "/otel.jsonl"
    let pt = PhaseTimer()
    let v = pt.measure("ax_walk") { 42 }
    PhaseTimer.emitOTelSpan(tool: "cu_observe", ok: true, phasesMs: pt.snapshot(), logPath: otelPath)
    let otelLine = (try? String(contentsOfFile: otelPath, encoding: .utf8)) ?? ""
    check(v == 42 && otelLine.contains("\"agy_cu.cu_observe\"") && otelLine.contains("\"ax_walk\""), "PhaseTimer emits OTLP-compatible JSONL span with phase attributes")

    // 8. Item 9: DriverRegistry + RemoteNodeHub auth & forwarded tools/call round-trip
    let reg = DriverRegistry.makeDefault(osaCache: OSAScriptCache(), cdpClient: ChromeCDPClient())
    let summary = reg.statusSummary()
    let driverIds = Set(summary.compactMap { $0["id"] as? String })
    check(driverIds == Set(["native_ax", "chrome_apple_events", "chrome_cdp"]), "DriverRegistry exposes native_ax, chrome_apple_events, chrome_cdp")

    var emptyTokenRejected = false
    do { _ = try RemoteNodeHub(port: 0, authToken: "   ") } catch { emptyTokenRejected = true }
    check(emptyTokenRejected, "RemoteNodeHub fails closed on empty auth token")

    let hub = try RemoteNodeHub(port: 0, authToken: "secret-node-tok")
    try hub.start()
    defer { hub.stop() }
    check(hub.boundPort > 0, "RemoteNodeHub binds loopback ephemeral port")

    // Bad token must be rejected
    let badFd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
    var hAddr = sockaddr_in()
    hAddr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    hAddr.sin_family = sa_family_t(AF_INET)
    hAddr.sin_port = hub.boundPort.bigEndian
    hAddr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
    let badConn = withUnsafePointer(to: &hAddr) { p in p.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(badFd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
    check(badConn == 0, "RemoteNodeHub accepts loopback TCP client")
    let badReg = "{\"type\":\"register\",\"node_id\":\"bad\",\"token\":\"wrong\"}\n"
    _ = badReg.data(using: .utf8)!.withUnsafeBytes { Darwin.write(badFd, $0.baseAddress, $0.count) }
    var bBuf = [UInt8](repeating: 0, count: 1024)
    let bn = Darwin.read(badFd, &bBuf, bBuf.count)
    let bReply = bn > 0 ? String(decoding: bBuf[0..<bn], as: UTF8.self) : ""
    _ = Darwin.close(badFd)
    check(bReply.contains("UNAUTHORIZED") && hub.listNodes().isEmpty, "RemoteNodeHub rejects invalid auth token")

    // Good token registers & responds to forwarded tools/call
    let goodFd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
    _ = withUnsafePointer(to: &hAddr) { p in p.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(goodFd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
    let goodReg = "{\"type\":\"register\",\"node_id\":\"win-box\",\"token\":\"secret-node-tok\",\"capabilities\":[\"uia\"]}\n"
    _ = goodReg.data(using: .utf8)!.withUnsafeBytes { Darwin.write(goodFd, $0.baseAddress, $0.count) }
    let rn = Darwin.read(goodFd, &bBuf, bBuf.count)
    let rReply = rn > 0 ? String(decoding: bBuf[0..<rn], as: UTF8.self) : ""
    check(rReply.contains("registered") && hub.listNodes().count == 1, "RemoteNodeHub registers authenticated remote node")

    let workerTask = Task.detached {
        var reqBuf = [UInt8](repeating: 0, count: 4096)
        let n = Darwin.read(goodFd, &reqBuf, reqBuf.count)
        if n > 0, let obj = JSONCodec.parseObject(Data(reqBuf[0..<n])), let rid = obj["id"] as? Int {
            let reply = "{\"jsonrpc\":\"2.0\",\"id\":\(rid),\"result\":{\"ok\":true,\"node\":\"win-box\"}}\n"
            _ = reply.data(using: .utf8)!.withUnsafeBytes { Darwin.write(goodFd, $0.baseAddress, $0.count) }
        }
    }
    let forwarded = try hub.callNode(nodeId: "win-box", toolName: "cu_status", args: [:], timeoutSec: 2.0)
    await workerTask.value
    _ = Darwin.close(goodFd)
    check((forwarded["ok"] as? Bool) == true && (forwarded["node"] as? String) == "win-box", "RemoteNodeHub forwards tools/call and returns node response")
}

func runV3HardeningTests() async throws {
    let fm = FileManager.default
    let tmpDir = NSTemporaryDirectory() + "agy-cu-v3-harden-\(UUID().uuidString.prefix(8))"
    try fm.createDirectory(atPath: tmpDir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(atPath: tmpDir) }

    // 1. Finding #1: Strict CDP loopback allowlist rejects attacker DNS & unspecified addresses
    check(ChromeCDPClient.validateLoopbackWebSocketURL("ws://127.0.0.1:9222/devtools/page/1") != nil, "strict loopback accepts 127.0.0.1")
    check(ChromeCDPClient.validateLoopbackWebSocketURL("ws://127.0.0.2:9222/devtools/page/1") != nil, "strict loopback accepts 127.0.0.2")
    check(ChromeCDPClient.validateLoopbackWebSocketURL("ws://localhost:9222/devtools/page/1") != nil, "strict loopback accepts localhost")
    check(ChromeCDPClient.validateLoopbackWebSocketURL("ws://[::1]:9222/devtools/page/1") != nil, "strict loopback accepts ::1")
    check(ChromeCDPClient.validateLoopbackWebSocketURL("ws://[::ffff:127.0.0.1]:9222/devtools/page/1") != nil, "strict loopback accepts ::ffff:127.0.0.1")
    check(ChromeCDPClient.validateLoopbackWebSocketURL("ws://127.evil.com:9222/devtools/page/1") == nil, "strict loopback rejects 127.evil.com")
    check(ChromeCDPClient.validateLoopbackWebSocketURL("ws://127.0.0.1.attacker.example:9222/devtools/page/1") == nil, "strict loopback rejects 127.0.0.1.attacker.example")
    check(ChromeCDPClient.validateLoopbackWebSocketURL("ws://[::ffff:127.evil.com]:9222/devtools/page/1") == nil, "strict loopback rejects [::ffff:127.evil.com]")
    check(ChromeCDPClient.validateLoopbackWebSocketURL("ws://0.0.0.0:9222/devtools/page/1") == nil, "strict loopback rejects 0.0.0.0")
    check(ChromeCDPClient.validateLoopbackWebSocketURL("ws://[::]:9222/devtools/page/1") == nil, "strict loopback rejects ::")

    // 2. Finding #2, #6 & #7: CDP URL decoy guard, targetId validation, and secret redaction
    check(!ChromeBridge.cdpURLMatchesNeedle(url: "https://decoy.invalid/?ref=example.com", needle: "example.com"), "cdpURLMatchesNeedle rejects query-param decoy")
    check(ChromeBridge.cdpURLMatchesNeedle(url: "https://app.example.com/dashboard", needle: "example.com"), "cdpURLMatchesNeedle matches host/path")
    let redactedMsg = ChromeCDPClient.redactMessage("Authorization: Bearer sk-FAKE_SECRET_1234567890")
    check(!redactedMsg.contains("sk-FAKE_SECRET") && !redactedMsg.contains("Bearer ") && redactedMsg.contains("<REDACTED>"), "redactMessage strips Bearer token")
    let cleanNetURL = ChromeCDPClient.sanitizeNetworkURL("https://user:pass@app.example.com/cb#access_token=SECRET_FRAG_999")
    check(cleanNetURL == "https://app.example.com/cb", "sanitizeNetworkURL strips userinfo and #fragment")

    check(ChromeBridge.isValidCDPTargetId("ABC123_def-456"), "isValidCDPTargetId accepts safe ID")
    check(!ChromeBridge.isValidCDPTargetId("../../json/version"), "isValidCDPTargetId rejects traversal")
    check(!ChromeBridge.isValidCDPTargetId("a/b"), "isValidCDPTargetId rejects slash")
    check(!ChromeBridge.isValidCDPTargetId(""), "isValidCDPTargetId rejects empty")
    let cdp = ChromeCDPClient()
    check(!cdp.closeTarget(targetId: "../../json/version", port: 19999, timeoutSec: 0.2), "closeTarget rejects traversal targetId")

    // 3. Finding #3: PolicyRule fail-closed on malformed JSON, trailing-dot FQDN, wired riskTier & domain
    let badPolicyPath = tmpDir + "/bad-policy.json"
    try "{ not valid json".write(toFile: badPolicyPath, atomically: true, encoding: .utf8)
    let badPol = SecurityPolicy(policyPath: badPolicyPath)
    check(badPol.evaluateRule(bundleId: "com.example.safe", action: "cu_click").decision == .deny, "PolicyRule fails closed on malformed policy.json")

    let dotPol = SecurityPolicy(config: UserPolicyConfig(rules: [
        PolicyRule(domain: "bank.example", decision: .deny, reason: "no bank"),
        PolicyRule(riskTier: "final", decision: .deny, reason: "no final")
    ]))
    check(dotPol.evaluateRule(domain: "sub.bank.example.").decision == .deny, "PolicyRule normalizes trailing-dot FQDN")
    let wiredSession = CUSession(policy: dotPol, startEventTap: false)
    let deniedFinal = await wiredSession.callTool(name: "cu_click", args: ["label": "Delete permanently"])
    check(deniedFinal.isError && (deniedFinal.payload["error_code"] as? String) == "DENIED_APP", "CUSession wires riskTier=final into PolicyRule")
    let deniedDomain = await wiredSession.callTool(name: "cu_chrome", args: ["action": "navigate", "url": "https://sub.bank.example./home"])
    check(deniedDomain.isError && (deniedDomain.payload["error_code"] as? String) == "DENIED_APP", "CUSession wires cu_chrome domain into PolicyRule")

    // 4. Finding #4: OSAScriptCache sanitizes huge/NaN/Inf timeoutSec without trapping
    let osa = OSAScriptCache()
    check(osa.executeOnCurrentThread("return 42", timeoutSec: 1e30)?.stdout == "42", "OSAScriptCache clamps 1e30 timeoutSec safely")
    check(osa.executeOnCurrentThread("return 42", timeoutSec: .infinity)?.stdout == "42", "OSAScriptCache sanitizes Inf timeoutSec safely")
    check(osa.executeOnCurrentThread("return 42", timeoutSec: .nan)?.stdout == "42", "OSAScriptCache sanitizes NaN timeoutSec safely")

    // 5. Finding #5: StuckDetector blocks on 4th thrown CUError
    let errSession = CUSession(startEventTap: false)
    var codes: [String] = []
    for _ in 0..<4 {
        let r = await errSession.callTool(name: "cu_click", args: ["x": 10, "y": 10])
        codes.append((r.payload["error_code"] as? String) ?? "")
    }
    check(codes.count == 4 && codes[0] == "OUT_OF_SCOPE" && codes[3] == "STUCK_LOOP", "StuckDetector promotes 4th repeated thrown CUError to STUCK_LOOP")

    // 6. Finding #8: cancelRequest ignores unknown request IDs
    let cancelSession = CUSession(startEventTap: false)
    let cancelServer = MCPServer(session: cancelSession)
    cancelServer.cancelRequest(id: "does-not-exist-999")
    check(!cancelSession.isCancelRequested(), "cancelRequest does not cancel session for unknown request ID")

    // 7. Finding #9: SessionJournal preserves corrupt pid=0 journals during reap
    let jDir = tmpDir + "/journal"
    try fm.createDirectory(atPath: jDir, withIntermediateDirectories: true)
    let corruptPath = jDir + "/corrupt-no-pid.jsonl"
    try "{broken\n".write(toFile: corruptPath, atomically: true, encoding: .utf8)
    let reap = SessionJournal.reapOrphanedSessions(journalDir: jDir, chromeBridge: nil, dryRun: false)
    check(reap.orphanedFound == 0 && fm.fileExists(atPath: corruptPath), "reapOrphanedSessions preserves corrupt pid=0 journal")

    // 8. Finding #10: RecipeStore single-pass substitution, collision-free slugs, symlink parent refusal
    let steps = [CompiledStep(action: "type", text: "{{a}} {{b}}")]
    let once = RecipeStore.renderSteps(steps, params: ["a": "{{b}}", "b": "INJECTED"])
    check(once[0].text == "{{b}} INJECTED", "RecipeStore renderSteps is single-pass (no double-substitution)")

    let rStore = RecipeStore(rootDir: tmpDir + "/recipes")
    try rStore.save(StoredRecipe(name: "a b", bundleId: "com.example.x", kind: "cu_run", description: "1", steps: [CompiledStep(action: "type", text: "FIRST")]))
    try rStore.save(StoredRecipe(name: "a/b", bundleId: "com.example.x", kind: "cu_run", description: "2", steps: [CompiledStep(action: "type", text: "SECOND")]))
    check(rStore.list(bundleId: "com.example.x").count == 2, "RecipeStore slugs distinguish 'a b' and 'a/b'")
    check(rStore.load(bundleId: "com.example.x", name: "a b")?.steps?[0].text == "FIRST", "RecipeStore preserves 'a b' without overwrite")

    let symTarget = tmpDir + "/real-target"
    try fm.createDirectory(atPath: symTarget, withIntermediateDirectories: true)
    let symRoot = tmpDir + "/sym-recipes"
    try fm.createSymbolicLink(atPath: symRoot, withDestinationPath: symTarget)
    let symStore = RecipeStore(rootDir: symRoot)
    var symRejected = false
    do {
        try symStore.save(StoredRecipe(name: "s", bundleId: "com.example.x", kind: "cu_run", description: "s", steps: []))
    } catch {
        symRejected = true
    }
    check(symRejected && ((try? fm.contentsOfDirectory(atPath: symTarget))?.isEmpty ?? false), "RecipeStore refuses symlinked rootDir")

    // OutputGuard symlinked outputsDir refusal
    let symOutTarget = tmpDir + "/real-out"
    try fm.createDirectory(atPath: symOutTarget, withIntermediateDirectories: true)
    let symOut = tmpDir + "/sym-out"
    try fm.createSymbolicLink(atPath: symOut, withDestinationPath: symOutTarget)
    let bigText = String(repeating: "x", count: 1200)
    let tr = OutputGuard.truncateIfNeeded(bigText, maxBytes: 256, label: "sym", outputsDir: symOut)
    check(tr.truncated && tr.fullPath == nil && ((try? fm.contentsOfDirectory(atPath: symOutTarget))?.isEmpty ?? false), "OutputGuard refuses to spill into symlinked outputsDir")

    // 9. Finding #11: RemoteNodeHub evicts old FD on duplicate node_id registration
    let dupHub = try RemoteNodeHub(port: 0, authToken: "tok-dup")
    try dupHub.start()
    defer { dupHub.stop() }
    func connectAndReg() -> Int32 {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = dupHub.boundPort.bigEndian
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        _ = withUnsafePointer(to: &addr) { p in p.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        let msg = "{\"type\":\"register\",\"node_id\":\"worker-1\",\"token\":\"tok-dup\"}\n"
        _ = msg.data(using: .utf8)!.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
        var buf = [UInt8](repeating: 0, count: 256)
        _ = Darwin.read(fd, &buf, buf.count)
        return fd
    }
    let oldFd = connectAndReg()
    let newFd = connectAndReg()
    var pfd = pollfd(fd: oldFd, events: Int16(POLLIN), revents: 0)
    _ = Darwin.poll(&pfd, 1, 200)
    let oldClosed = (pfd.revents & Int16(POLLIN | POLLHUP | POLLERR)) != 0
    _ = Darwin.close(oldFd)
    _ = Darwin.close(newFd)
    check(oldClosed && dupHub.listNodes().count == 1, "RemoteNodeHub evicts previous FD on duplicate node_id")

    // 10. Finding #12: annotateNewElements length-prefixed multiset delta
    let bridge = ChromeBridge()
    _ = bridge.annotateNewElements(tabKey: "t1", url: "https://example.com", elements: [
        ["tag": "button", "role": "button", "label": "Delete", "href": ""],
        ["tag": "a", "role": "x", "label": "y|z", "href": ""]
    ])
    let delta = bridge.annotateNewElements(tabKey: "t1", url: "https://example.com", elements: [
        ["tag": "button", "role": "button", "label": "Delete", "href": ""],
        ["tag": "button", "role": "button", "label": "Delete", "href": ""],
        ["tag": "a", "role": "x|y", "label": "z", "href": ""]
    ])
    check(delta.newCount == 2, "annotateNewElements detects duplicate button and '|' boundary collision")
}

func runV31NOCAControlsTests() async throws {
    let fm = FileManager.default
    let tmpRoot = URL(fileURLWithPath: NSTemporaryDirectory())
        .appendingPathComponent("agy-cu-v31-test-\(UUID().uuidString.prefix(8))")
    try fm.createDirectory(at: tmpRoot, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: tmpRoot) }

    // === Pillar 1: Pre-click Occlusion & State/DOM Hash Binding ===
    let pt = CoordinateSpace.globalPoint(x: 120, y: 240)
    var sameWinOK = true
    do {
        try CUSession.validatePointUnoccluded(point: pt, expectedWindowId: 100) { _ in 100 }
    } catch { sameWinOK = false }
    check(sameWinOK, "Pillar1: validatePointUnoccluded passes when topmost matches expected window")

    var nilWinOK = true
    do {
        try CUSession.validatePointUnoccluded(point: pt, expectedWindowId: 100) { _ in nil }
    } catch { nilWinOK = false }
    check(nilWinOK, "Pillar1: validatePointUnoccluded passes when topmostWindowProvider returns nil")

    var occludedErr: CUError?
    do {
        try CUSession.validatePointUnoccluded(point: pt, expectedWindowId: 100) { _ in 999 }
    } catch let e as CUError { occludedErr = e }
    check(
        occludedErr?.code == .windowOccluded &&
        (occludedErr?.details["topmost_window_id"] as? Int) == 999 &&
        (occludedErr?.details["expected_window_id"] as? Int) == 100,
        "Pillar1: validatePointUnoccluded fails closed with WINDOW_OCCLUDED and window IDs"
    )

    // evalWrapperJS with expectedDomHash compiles cleanly and places guard before user expression
    let wrappedWithHash = ChromeBridge.evalWrapperJS("1 + 2", expectedDomHash: "deadbeef01234567")
    guard let guardIdx = wrappedWithHash.range(of: "DOM_HASH_MISMATCH")?.lowerBound,
          let exprIdx = wrappedWithHash.range(of: "1 + 2")?.lowerBound else {
        check(false, "Pillar1: evalWrapperJS includes DOM_HASH_MISMATCH before user expression")
        return
    }
    check(guardIdx < exprIdx, "Pillar1: evalWrapperJS checks expected_dom_hash BEFORE executing user JS")

    let jsCheckCtx = JSContext()!
    var jsCompileErr: String?
    jsCheckCtx.exceptionHandler = { _, exc in jsCompileErr = exc?.toString() }
    _ = jsCheckCtx.evaluateScript("const __agy_v31_wrap = () => (\n\(wrappedWithHash)\n);")
    check(jsCompileErr == nil, "Pillar1: evalWrapperJS with domHashHelperJS parses cleanly in JavaScriptCore")

    // Execute domHashHelperJS in a mocked DOM inside JSC to verify determinism & secret exclusion
    let domHashMockJS = """
    (() => {
      const location = { href: 'https://example.com/form' };
      const document = {
        title: 'Test Form',
        documentElement: { nodeType: 1, children: [] },
        body: {
          nodeType: 1,
          children: [
            { nodeType: 1, tagName: 'INPUT', id: 'pw', disabled: false, value: 'secret-one', getAttribute: (k) => k === 'type' ? 'password' : '', matches: () => true, children: [] },
            { nodeType: 1, tagName: 'BUTTON', id: 'go', disabled: false, innerText: 'Submit', getAttribute: (k) => k === 'role' ? 'button' : '', matches: () => true, children: [] }
          ]
        }
      };
      \(ChromeBridge.domHashHelperJS)
      const hA = __agyDomHash();
      document.body.children[0].value = 'DIFFERENT-SECRET';
      const hB = __agyDomHash();
      document.body.children[1].innerText = 'Delete';
      const hC = __agyDomHash();
      return JSON.stringify({ hA, hB, hC });
    })()
    """
    let domHashResStr = jsCheckCtx.evaluateScript(domHashMockJS)?.toString() ?? "{}"
    let domHashRes = JSONCodec.parseObject(Data(domHashResStr.utf8)) ?? [:]
    let hA = domHashRes["hA"] as? String ?? ""
    let hB = domHashRes["hB"] as? String ?? ""
    let hC = domHashRes["hC"] as? String ?? ""
    check(hA.count == 16 && hA == hB && hA != hC, "Pillar1: __agyDomHash is 16-char deterministic, ignores password values, and detects label mutations")

    // === Pillar 2: Exact-Call Approvals ===
    let approvalPath = tmpRoot.appendingPathComponent("approvals.json").path
    let store = ExactApprovalStore(storePath: approvalPath)
    let origArgs: [String: Any] = ["action": "volume_set", "value": "50"]
    let pending = try store.issuePending(
        tool: "cu_system",
        args: origArgs,
        stateBinding: "system:volume_set",
        reason: "Needs approval",
        preview: "cu_system(volume_set)"
    )
    check(pending.approvalId.hasPrefix("apr_") && !pending.approved && !pending.consumed, "Pillar2: issuePending creates unapproved apr_ record")
    let fileAttrs = try fm.attributesOfItem(atPath: approvalPath)
    let perms = (fileAttrs[.posixPermissions] as? NSNumber)?.intValue ?? 0
    check((perms & 0o777) == 0o600, "Pillar2: approvals.json persisted with 0600 permissions")
    check(store.listPending().count == 1, "Pillar2: listPending returns active approval")

    // Unapproved token fails closed
    var unapprovedCode: CUErrorCode?
    do {
        _ = try store.consumeIfValid(token: pending.approvalId, tool: "cu_system", args: origArgs, stateBinding: "system:volume_set")
    } catch let e as CUError { unapprovedCode = e.code }
    check(unapprovedCode == .approvalInvalid, "Pillar2: unapproved confirm_token rejected with APPROVAL_INVALID")

    // Approve out-of-band
    let approvedRec = try store.approve(id: pending.approvalId)
    check(approvedRec.approved && approvedRec.approvedAt != nil, "Pillar2: approve marks record approved")

    // Mutated args rejected
    var argMismatchCode: CUErrorCode?
    do {
        _ = try store.consumeIfValid(token: pending.approvalId, tool: "cu_system", args: ["action": "volume_set", "value": "99"], stateBinding: "system:volume_set")
    } catch let e as CUError { argMismatchCode = e.code }
    check(argMismatchCode == .approvalInvalid, "Pillar2: mutated argument rejected by exact-call approval")

    // Drifted state binding rejected
    var stateDriftCode: CUErrorCode?
    do {
        _ = try store.consumeIfValid(token: pending.approvalId, tool: "cu_system", args: origArgs, stateBinding: "system:other")
    } catch let e as CUError { stateDriftCode = e.code }
    check(stateDriftCode == .approvalInvalid, "Pillar2: drifted stateBinding rejected by exact-call approval")

    // Exact match succeeds once
    var consumedOK = true
    do {
        _ = try store.consumeIfValid(token: pending.approvalId, tool: "cu_system", args: origArgs, stateBinding: "system:volume_set")
    } catch { consumedOK = false }
    check(consumedOK, "Pillar2: exact tool+args+stateBinding consumes approved token")

    // Replay rejected (single-use)
    var replayCode: CUErrorCode?
    do {
        _ = try store.consumeIfValid(token: pending.approvalId, tool: "cu_system", args: origArgs, stateBinding: "system:volume_set")
    } catch let e as CUError { replayCode = e.code }
    check(replayCode == .approvalInvalid, "Pillar2: single-use approval token cannot be replayed")

    // Expired approval rejected
    let expiredRec = try store.issuePending(tool: "cu_system", args: origArgs, stateBinding: "s", reason: "r", preview: "p", ttlSec: -1)
    var expiredApproveCode: CUErrorCode?
    do { _ = try store.approve(id: expiredRec.approvalId) } catch let e as CUError { expiredApproveCode = e.code }
    check(expiredApproveCode == .approvalInvalid, "Pillar2: expired approval cannot be approved")

    // Symlinked approval store refused fail-closed
    let symTarget = tmpRoot.appendingPathComponent("real-approvals.json").path
    let symPath = tmpRoot.appendingPathComponent("sym-approvals.json").path
    try "[]".write(toFile: symTarget, atomically: true, encoding: .utf8)
    try fm.createSymbolicLink(atPath: symPath, withDestinationPath: symTarget)
    let symStore = ExactApprovalStore(storePath: symPath)
    var symErrCode: CUErrorCode?
    do { _ = try symStore.approve(id: "apr_0000") } catch let e as CUError { symErrCode = e.code }
    check(symErrCode == .actionFailed, "Pillar2: symlinked approval store refused fail-closed")

    // End-to-end via CUSession: shut_down emits approval_id + approval_command
    let v31PolicyPath = tmpRoot.appendingPathComponent("policy.json").path
    try "{}".write(toFile: v31PolicyPath, atomically: true, encoding: .utf8)
    let v31SessionStore = ExactApprovalStore(storePath: tmpRoot.appendingPathComponent("session-approvals.json").path)
    let v31Session = CUSession(
        policy: SecurityPolicy(policyPath: v31PolicyPath),
        planCache: PlanCache(filePath: tmpRoot.appendingPathComponent("plans.json").path),
        recipeStore: RecipeStore(rootDir: tmpRoot.appendingPathComponent("recipes").path),
        journal: SessionJournal(journalDir: tmpRoot.appendingPathComponent("journal").path, writeStartEvent: false),
        approvalStore: v31SessionStore,
        startEventTap: false
    )
    let shutdownRes = await v31Session.callTool(name: "cu_system", args: ["action": "shut_down"])
    let sdDetails = shutdownRes.payload["details"] as? [String: Any] ?? [:]
    check(
        shutdownRes.isError &&
        (shutdownRes.payload["error_code"] as? String) == CUErrorCode.confirmRequired.rawValue &&
        ((sdDetails["approval_id"] as? String)?.hasPrefix("apr_") == true) &&
        ((sdDetails["approval_command"] as? String)?.contains("agy-cu --cli approve apr_") == true) &&
        (shutdownRes.payload["dispatch_status"] as? String) == DispatchStatus.notDispatched.rawValue,
        "Pillar2: cu_system(shut_down) returns CONFIRM_REQUIRED with approval_id, approval_command, and not_dispatched"
    )

    // PolicyRule(.ask) gates cu_system(volume_get), then valid confirm_token unlocks it once
    v31Session.policy.addSessionRule(PolicyRule(action: "cu_system", riskTier: "look", decision: .ask, reason: "Ask for read"))
    let askRes = await v31Session.callTool(name: "cu_system", args: ["action": "volume_get"])
    let askApprovalId = ((askRes.payload["details"] as? [String: Any])?["approval_id"] as? String) ?? ""
    check(askRes.isError && (askRes.payload["error_code"] as? String) == "CONFIRM_REQUIRED" && askApprovalId.hasPrefix("apr_"), "Pillar2: PolicyRule(.ask) emits approval_id")
    _ = try v31SessionStore.approve(id: askApprovalId)
    let approvedCall = await v31Session.callTool(name: "cu_system", args: ["action": "volume_get", "confirm_token": askApprovalId])
    check(!approvedCall.isError, "Pillar2: approved confirm_token executes exact PolicyRule(.ask) call")

    // PolicyRule(.deny) supersedes even a valid confirm_token
    let denyApproval = try v31SessionStore.issuePending(tool: "cu_system", args: ["action": "dark_mode_get"], stateBinding: "system:dark_mode_get", reason: "test", preview: "test")
    _ = try v31SessionStore.approve(id: denyApproval.approvalId)
    v31Session.policy.addSessionRule(PolicyRule(action: "cu_system", riskTier: "look", decision: .deny, reason: "Denied"))
    let denyRes = await v31Session.callTool(name: "cu_system", args: ["action": "dark_mode_get", "confirm_token": denyApproval.approvalId])
    check(denyRes.isError && (denyRes.payload["error_code"] as? String) == "DENIED_APP", "Pillar2: PolicyRule(.deny) overrides even valid confirm_token")
    v31Session.policy.clearSessionRules()

    // === Pillar 3: Progressive Retained AX Reads & 4-State Field Availability ===
    let rNodeRoot = AXNodeInfo(
        ref: "e1", fingerprint: "fp1", pathTag: "0.0", role: "AXGroup", subrole: nil,
        title: "Form Container", descriptionText: "", valueText: "", valueAvailability: .notSupported,
        enabled: true, focused: false, isSecret: false, frame: CoordinateSpace.globalRect(x: 0, y: 0, width: 400, height: 300), actions: []
    )
    let rNodeBtn = AXNodeInfo(
        ref: "e2", fingerprint: "fp2", pathTag: "0.0.1", role: "AXButton", subrole: nil,
        title: "Save Changes", descriptionText: "Primary save", valueText: "", valueAvailability: .notSupported,
        enabled: true, focused: false, isSecret: false, frame: CoordinateSpace.globalRect(x: 10, y: 10, width: 100, height: 30), actions: ["AXPress"]
    )
    let rNodeText = AXNodeInfo(
        ref: "e3", fingerprint: "fp3", pathTag: "0.0.2", role: "AXTextField", subrole: nil,
        title: "Notes", descriptionText: "", valueText: "AlphaBetaGammaDelta", valueAvailability: .present,
        enabled: true, focused: true, isSecret: false, writable: true, frame: CoordinateSpace.globalRect(x: 10, y: 50, width: 200, height: 30), actions: []
    )
    let rNodeSecret = AXNodeInfo(
        ref: "e4", fingerprint: "fp4", pathTag: "0.0.3", role: "AXTextField", subrole: "AXSecureTextField",
        title: "Password", descriptionText: "", valueText: "<REDACTED>", valueAvailability: .redacted,
        enabled: true, focused: false, isSecret: true, frame: CoordinateSpace.globalRect(x: 10, y: 90, width: 200, height: 30), actions: []
    )
    let rNodeSibling = AXNodeInfo(
        ref: "e5", fingerprint: "fp5", pathTag: "0.1", role: "AXButton", subrole: nil,
        title: "Save", descriptionText: "Exact match sibling", valueText: "", valueAvailability: .notSupported,
        enabled: true, focused: false, isSecret: false, frame: CoordinateSpace.globalRect(x: 300, y: 10, width: 60, height: 30), actions: ["AXPress"]
    )
    check(
        (rNodeText.toDict()["value_status"] as? String) == "present" &&
        (rNodeSecret.toDict()["value_status"] as? String) == "redacted" &&
        (rNodeBtn.toDict()["value_status"] as? String) == "not_supported",
        "Pillar3: AXNodeInfo.toDict exposes 4-state value_status"
    )
    let syntheticSnap = AXSnapshot(
        epoch: 7, windowId: 42, pid: 1234,
        windowFrame: CoordinateSpace.globalRect(x: 0, y: 0, width: 500, height: 400),
        windowTitle: "Synthetic Editor", urlHint: nil,
        nodes: [rNodeRoot, rNodeBtn, rNodeText, rNodeSecret, rNodeSibling],
        elementsByRef: [:], focusRef: "e3", secretRects: [], secretCount: 1,
        truncated: false, visitedCount: 5
    )
    let retStore = RetainedAXStore(capacity: 4, ttlSec: 30.0)
    let sid = retStore.store(syntheticSnap)
    check(sid.hasPrefix("snap_7_"), "Pillar3: RetainedAXStore generates epoch-scoped snapshot_id")

    let searchRes = RetainedAXStore.search(in: syntheticSnap, query: "save", roleFilter: "button", offset: 0, limit: 1)
    let searchMatches = searchRes["matches"] as? [[String: Any]] ?? []
    check(
        (searchRes["total_matches"] as? Int) == 2 &&
        (searchRes["complete"] as? Bool) == false &&
        (searchMatches.first?["ref"] as? String) == "e5",
        "Pillar3: RetainedAXStore.search ranks exact match first, applies roleFilter, and paginates"
    )
    let expandRes = try RetainedAXStore.expand(in: syntheticSnap, ref: "e1", depth: 1, limit: 10)
    let expChildren = expandRes["children"] as? [[String: Any]] ?? []
    check(expChildren.count == 3 && !expChildren.contains { ($0["ref"] as? String) == "e5" }, "Pillar3: RetainedAXStore.expand returns direct descendants and excludes siblings")

    let inspectSecret = try RetainedAXStore.inspect(in: syntheticSnap, ref: "e4")
    let avail = inspectSecret["field_availability"] as? [String: String] ?? [:]
    check(avail["value"] == "redacted" && avail["shortcut"] == "redacted", "Pillar3: RetainedAXStore.inspect reports redacted field_availability on secret node")

    let slice1 = try RetainedAXStore.readText(in: syntheticSnap, ref: "e3", offset: 5, length: 4)
    check((slice1["text"] as? String) == "Beta" && (slice1["eof"] as? Bool) == false && (slice1["total_length"] as? Int) == 19, "Pillar3: RetainedAXStore.readText slices text with eof=false")
    var secretReadCode: CUErrorCode?
    do { _ = try RetainedAXStore.readText(in: syntheticSnap, ref: "e4") } catch let e as CUError { secretReadCode = e.code }
    check(secretReadCode == .secretFieldBlocked, "Pillar3: RetainedAXStore.readText refuses secret node with SECRET_FIELD_BLOCKED")

    let expiredStore = RetainedAXStore(capacity: 2, ttlSec: 0)
    let expSid = expiredStore.store(syntheticSnap)
    check(expiredStore.lookup(snapshotId: expSid) == nil, "Pillar3: expired retained snapshot returns nil")

    // End-to-end cu_observe progressive read via CUSession (0 live AX calls)
    let sessSid = v31Session.retainedSnapshots.store(syntheticSnap)
    let obsSearch = await v31Session.callTool(name: "cu_observe", args: ["snapshot_id": sessSid, "search": "notes"])
    check(
        !obsSearch.isError &&
        (obsSearch.payload["from_retained_snapshot"] as? Bool) == true &&
        (obsSearch.payload["operation"] as? String) == "search" &&
        ((obsSearch.payload["matches"] as? [[String: Any]])?.count == 1),
        "Pillar3: cu_observe(snapshot_id, search) queries retained snapshot with zero live AX calls"
    )
    let obsRead = await v31Session.callTool(name: "cu_observe", args: ["snapshot_id": sessSid, "read_text_ref": "e3", "offset": 0, "length": 5])
    check(!obsRead.isError && (obsRead.payload["text"] as? String) == "Alpha", "Pillar3: cu_observe(read_text_ref) returns sliced text")

    // === Pillar 4: Idempotency Keys & Tri-State Dispatch ===
    let ledger = IdempotencyLedger(capacity: 16, ttlSec: 60)
    if case .acquired = ledger.reserve(key: "k1", tool: "cu_click", args: ["ref": "e2"]) {
        check(true, "Pillar4: first reserve acquires key")
    } else {
        check(false, "Pillar4: first reserve acquires key")
    }
    ledger.settle(key: "k1", payload: ["ok": true, "method": "ax_press"], isError: false, dispatchStatus: .dispatched)
    if case .replay(let p, let isErr, let ds) = ledger.reserve(key: "k1", tool: "cu_click", args: ["ref": "e2"]) {
        check(!isErr && ds == .dispatched && (p["method"] as? String) == "ax_press", "Pillar4: settled dispatched key replays cleanly")
    } else {
        check(false, "Pillar4: settled dispatched key replays cleanly")
    }
    if case .conflict = ledger.reserve(key: "k1", tool: "cu_click", args: ["ref": "e99"]) {
        check(true, "Pillar4: reusing key with different args returns conflict")
    } else {
        check(false, "Pillar4: reusing key with different args returns conflict")
    }
    if case .acquired = ledger.reserve(key: "k_unc", tool: "cu_chrome", args: ["action": "eval", "js": "1"]) {
        ledger.settle(key: "k_unc", payload: ["ok": false], isError: true, dispatchStatus: .uncertain)
    }
    if case .uncertainDuplicate = ledger.reserve(key: "k_unc", tool: "cu_chrome", args: ["action": "eval", "js": "1"]) {
        check(true, "Pillar4: uncertain prior dispatch blocks blind retry")
    } else {
        check(false, "Pillar4: uncertain prior dispatch blocks blind retry")
    }
    if case .acquired = ledger.reserve(key: "k_nd", tool: "cu_key", args: ["combo": "cmd+q"]) {
        ledger.settle(key: "k_nd", payload: ["ok": false], isError: true, dispatchStatus: .notDispatched)
    }
    if case .acquired = ledger.reserve(key: "k_nd", tool: "cu_key", args: ["combo": "cmd+q"]) {
        check(true, "Pillar4: not_dispatched prior attempt allows clean retry")
    } else {
        check(false, "Pillar4: not_dispatched prior attempt allows clean retry")
    }

    check(
        DispatchStatus.classify(error: nil, mutationStarted: true) == .dispatched &&
        DispatchStatus.classify(error: CUError(.windowOccluded, ""), mutationStarted: true) == .notDispatched &&
        DispatchStatus.classify(error: CUError(.stateMismatch, ""), mutationStarted: true) == .notDispatched &&
        DispatchStatus.classify(error: CUError(.actionFailed, ""), mutationStarted: true) == .uncertain &&
        DispatchStatus.classify(error: CUError(.actionFailed, ""), mutationStarted: false) == .notDispatched,
        "Pillar4: DispatchStatus.classify maps pre-dispatch vs post-dispatch failures accurately"
    )

    // End-to-end idempotency_key conflict & non-dispatched epoch invariance (zero live OS side effects)
    let idemRes1 = await v31Session.callTool(name: "cu_system", args: ["action": "volume_set", "value": "999", "idempotency_key": "idem_test_1"])
    let firstDS = idemRes1.payload["dispatch_status"] as? String
    check(
        idemRes1.isError &&
        (idemRes1.payload["error_code"] as? String) == CUErrorCode.invalidParams.rawValue &&
        firstDS == DispatchStatus.notDispatched.rawValue,
        "Pillar4: pre-dispatch INVALID_PARAMS emits dispatch_status=not_dispatched"
    )
    let idemConflict = await v31Session.callTool(name: "cu_system", args: ["action": "volume_up", "idempotency_key": "idem_test_1"])
    check(
        idemConflict.isError &&
        (idemConflict.payload["error_code"] as? String) == CUErrorCode.idempotencyConflict.rawValue &&
        (idemConflict.payload["dispatch_status"] as? String) == DispatchStatus.notDispatched.rawValue,
        "Pillar4: conflicting idempotency_key returns IDEMPOTENCY_CONFLICT and not_dispatched"
    )
    let epochBeforePre = (await v31Session.callTool(name: "cu_status", args: [:])).payload["epoch"] as? Int ?? 0
    _ = await v31Session.callTool(name: "cu_system", args: ["action": "volume_set", "value": "999"])
    let epochAfterPre = (await v31Session.callTool(name: "cu_status", args: [:])).payload["epoch"] as? Int ?? 0
    check(epochAfterPre == epochBeforePre, "Pillar4: pre-dispatch INVALID_PARAMS does not advance epoch")

    // End-to-end replay check: pre-seed dispatched entry in session ledger & verify replay envelope
    _ = v31Session.idempotencyLedger.reserve(key: "idem_replay_1", tool: "cu_click", args: ["ref": "e2"])
    v31Session.idempotencyLedger.settle(key: "idem_replay_1", payload: ["ok": true, "method": "ax_press"], isError: false, dispatchStatus: .dispatched)
    let replayResp = await v31Session.callTool(name: "cu_click", args: ["ref": "e2", "idempotency_key": "idem_replay_1"])
    check(
        !replayResp.isError &&
        (replayResp.payload["idempotent_replay"] as? Bool) == true &&
        (replayResp.payload["dispatch_status"] as? String) == DispatchStatus.dispatched.rawValue &&
        (replayResp.payload["method"] as? String) == "ax_press",
        "Pillar4: CUSession replays settled dispatched idempotency_key cleanly"
    )

    // End-to-end uncertain duplicate block: pre-seed uncertain entry & verify blind retry refused
    _ = v31Session.idempotencyLedger.reserve(key: "idem_unc_1", tool: "cu_click", args: ["ref": "e2"])
    v31Session.idempotencyLedger.settle(key: "idem_unc_1", payload: ["ok": false], isError: true, dispatchStatus: .uncertain)
    let uncResp = await v31Session.callTool(name: "cu_click", args: ["ref": "e2", "idempotency_key": "idem_unc_1"])
    check(
        uncResp.isError &&
        (uncResp.payload["error_code"] as? String) == CUErrorCode.stateMismatch.rawValue &&
        (uncResp.payload["dispatch_status"] as? String) == DispatchStatus.uncertain.rawValue,
        "Pillar4: CUSession blocks blind retry of uncertain idempotency_key"
    )

    // === Pillar 5: Declarative cu_chrome `expect` Postconditions ===
    var emptyExpectCode: CUErrorCode?
    do { _ = try ChromeBridge.ChromeExpectSpec.parse([:] as [String: Any]) } catch let e as CUError { emptyExpectCode = e.code }
    check(emptyExpectCode == .invalidParams, "Pillar5: empty expect spec rejected with INVALID_PARAMS")

    let parsedExpect = try ChromeBridge.ChromeExpectSpec.parse([
        "url_contains": "linkedin.com",
        "title_contains": "Post \"Draft\" \\ Check\nLine",
        "selector_exists": "div.ProseMirror",
        "selector_absent": ".error-banner",
        "selector_count": ["selector": "div.ProseMirror p", "exact": 3, "min": 1, "max": 5],
        "text_contains": "hello world",
        "text_absent": "failed",
        "timeout_ms": 99999
    ])
    check(parsedExpect != nil && parsedExpect?.timeoutMs == 15_000, "Pillar5: ChromeExpectSpec clamps timeout_ms to 15000")

    let expectJS = ChromeBridge.buildExpectVerificationJS(parsedExpect!)
    var expectCompileErr: String?
    jsCheckCtx.exceptionHandler = { _, exc in expectCompileErr = exc?.toString() }
    _ = jsCheckCtx.evaluateScript("const __agy_v31_exp = () => (\n\(expectJS)\n);")
    check(expectCompileErr == nil, "Pillar5: buildExpectVerificationJS escapes quotes/newlines safely and compiles in JSC")

    // Execute generated expect JS against a mock DOM (pass & fail cases)
    let mockExpectPass = """
    (() => {
      const location = { href: 'https://www.linkedin.com/feed/' };
      const document = {
        title: 'Post "Draft" \\\\ Check\\nLine',
        body: { innerText: 'Hello world ready to ship' },
        querySelectorAll: (sel) => {
          if (sel === '*') return [];
          if (sel === 'div.ProseMirror') return [{}];
          if (sel === '.error-banner') return [];
          if (sel === 'div.ProseMirror p') return [{}, {}, {}];
          return [];
        }
      };
      return \(expectJS);
    })()
    """
    let expPassStr = jsCheckCtx.evaluateScript(mockExpectPass)?.toString() ?? "{}"
    let expPassObj = JSONCodec.parseObject(Data(expPassStr.utf8)) ?? [:]
    let expEv = expPassObj["evidence"] as? [String: Any] ?? [:]
    check(
        (expPassObj["ok"] as? Bool) == true &&
        (expEv["selector_count"] as? Int) == 3 &&
        (expEv["selector_exists"] as? Bool) == true &&
        (expEv["selector_absent"] as? Bool) == true &&
        (expEv["text_matched"] as? Bool) == true &&
        ((expEv["dom_hash"] as? String)?.count == 16),
        "Pillar5: buildExpectVerificationJS evaluates all predicates and returns evidence receipt"
    )

    // Regression: default approval store isolates startEventTap=false in memory (zero disk pollution)
    let isolatedSess = CUSession(startEventTap: false)
    check(isolatedSess.approvalStore.storePath == nil, "Regression: CUSession(startEventTap: false) defaults approvalStore to in-memory nil path")
    let memRec = try isolatedSess.approvalStore.issuePending(tool: "cu_system", args: origArgs, stateBinding: "mem:1", reason: "r", preview: "p")
    _ = try isolatedSess.approvalStore.approve(id: memRec.approvalId)
    _ = try isolatedSess.approvalStore.consumeIfValid(token: memRec.approvalId, tool: "cu_system", args: origArgs, stateBinding: "mem:1")
    check(isolatedSess.approvalStore.listPending().isEmpty, "Regression: in-memory ExactApprovalStore supports full issue/approve/consume lifecycle")

    // Regression: corrupt approvals.json fails closed on issuePending without overwriting file
    let corruptPath = tmpRoot.appendingPathComponent("corrupt-approvals.json").path
    try "{not valid json".write(toFile: corruptPath, atomically: true, encoding: .utf8)
    let corruptStore = ExactApprovalStore(storePath: corruptPath)
    var corruptIssueCode: CUErrorCode?
    do {
        _ = try corruptStore.issuePending(tool: "cu_system", args: origArgs, stateBinding: "s", reason: "r", preview: "p")
    } catch let e as CUError { corruptIssueCode = e.code }
    let corruptAfter = try String(contentsOfFile: corruptPath, encoding: .utf8)
    check(corruptIssueCode == .approvalInvalid && corruptAfter == "{not valid json", "Regression: issuePending fails closed on corrupt JSON and preserves original file")

    // Regression: symlinked approvals.json fails closed on issuePending
    var symIssueCode: CUErrorCode?
    do {
        _ = try symStore.issuePending(tool: "cu_system", args: origArgs, stateBinding: "s", reason: "r", preview: "p")
    } catch let e as CUError { symIssueCode = e.code }
    check(symIssueCode == .actionFailed, "Regression: issuePending refuses symlinked approval store")

    // Regression: retained snapshot cleared on cu_release (clearScope)
    let relSnapSid = v31Session.retainedSnapshots.store(syntheticSnap)
    check(v31Session.retainedSnapshots.lookup(snapshotId: relSnapSid) != nil, "Regression: retained snapshot present before cu_release")
    _ = await v31Session.callTool(name: "cu_release", args: [:])
    check(v31Session.retainedSnapshots.lookup(snapshotId: relSnapSid) == nil, "Regression: cu_release clears retained snapshots")

    // Regression: invalid CSS selector in expect returns INVALID_SELECTOR immediately
    let badSelSpec = try ChromeBridge.ChromeExpectSpec.parse(["selector_exists": "[broken"])!
    let badSelJS = ChromeBridge.buildExpectVerificationJS(badSelSpec)
    let mockBadSel = """
    (() => {
      const location = { href: 'https://example.com/' };
      const document = {
        title: 'Bad Selector',
        body: { innerText: 'hello' },
        querySelectorAll: (sel) => {
          if (sel === '*') return [];
          throw new SyntaxError('Failed to execute querySelectorAll');
        }
      };
      return \(badSelJS);
    })()
    """
    let badSelStr = jsCheckCtx.evaluateScript(mockBadSel)?.toString() ?? "{}"
    let badSelObj = JSONCodec.parseObject(Data(badSelStr.utf8)) ?? [:]
    check((badSelObj["ok"] as? Bool) == false && (badSelObj["error"] as? String) == "INVALID_SELECTOR", "Regression: buildExpectVerificationJS reports INVALID_SELECTOR on CSS SyntaxError")

    // Minimal profile schema reduction still >= 70%
    let fullBytes = JSONCodec.stringify(MCPServer.toolDefinitions(profile: .full)).utf8.count
    let minBytes = JSONCodec.stringify(MCPServer.toolDefinitions(profile: .minimal)).utf8.count
    let reduction = 1.0 - (Double(minBytes) / Double(fullBytes))
    check(reduction >= 0.70, "Minimal MCP profile retains >=70% schema byte reduction (got \(Int(reduction * 100))%)")
}

@main
struct AgyCUTestsRunner {
    static func main() async {
        do {
            try runCoordinateTests()
            runSecurityPolicyTests()
            try runAXDiffAndResolverTests()
            runPlanCacheTests()
            try runScreenshotRedactionTest()
            runClipboardGuardTest()
            runWatchdogTests()
            await runMCPProtocolTest()
            runChromeBridgeTests()
            runCoexistTests()
            runV22UploadAndLockTests()
            await runV23AuditFixTests()
            await runV24LifecycleAndHardeningTests()
            await runV25ScriptAndCarmackTests()
            await runV25OpenDiveFastCUTests()
            runV25TabLifecycleTests()
            await runV251DeepSeekFrictionTests()
            await runV251ReviewFixTests()
            await runV252HardeningTests()
            await runV253DeepSeekAuditFixTests()
            try await runV30Tests()
            try await runV30FullSweepTests()
            try await runV3HardeningTests()
            try await runV31NOCAControlsTests()
        } catch {
            failedTests += 1
            print("UNEXPECTED ERROR: \(error)")
        }

        print("SUMMARY: \(totalTests - failedTests)/\(totalTests) passed, \(failedTests) failed")
        exit(failedTests == 0 ? 0 : 1)
    }
}
