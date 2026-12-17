import AgyCUCore
import AppKit
import CoreGraphics
import Foundation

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
    check(initResp.contains("\"protocolVersion\":\"2024-11-05\"") && initResp.contains("agy-cu") && initResp.contains("2.2.0"), "MCP initialize responds cleanly with v2.2.0")

    let listLine = "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/list\",\"params\":{}}"
    let listResp = await server.handleJSONLine(listLine) ?? ""
    if let data = listResp.data(using: .utf8),
       let obj = JSONCodec.parseObject(data),
       let result = obj["result"] as? [String: Any],
       let tools = result["tools"] as? [[String: Any]] {
        let names = Set(tools.compactMap { $0["name"] as? String })
        check(tools.count == 14 && names.contains("cu_run") && names.contains("cu_chrome") && names.contains("cu_file_pick"), "MCP tools/list returns all 14 tools including cu_run, cu_chrome, and cu_file_pick (got \(tools.count))")
        let scopeSchema = (tools.first(where: { ($0["name"] as? String) == "cu_scope" })?["inputSchema"] as? [String: Any])?["properties"] as? [String: Any]
        let chromeProps = ((tools.first(where: { ($0["name"] as? String) == "cu_chrome" })?["inputSchema"] as? [String: Any])?["properties"] as? [String: Any]) ?? [:]
        let chromeActionEnum = (chromeProps["action"] as? [String: Any])?["enum"] as? [String] ?? []
        check(scopeSchema?["background"] != nil && chromeActionEnum.contains("extract_page") && chromeActionEnum.contains("new_tab") && chromeActionEnum.contains("upload_file") && chromeProps["drop_selector"] != nil, "MCP schemas include background coexist, extract_page, new_tab, upload_file, and drop_selector")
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
        } catch {
            failedTests += 1
            print("UNEXPECTED ERROR: \(error)")
        }

        print("SUMMARY: \(totalTests - failedTests)/\(totalTests) passed, \(failedTests) failed")
        exit(failedTests == 0 ? 0 : 1)
    }
}
