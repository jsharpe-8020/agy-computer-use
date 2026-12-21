import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

/// High-speed transactional micro-program VM (`cu_run`) with event-driven AXObserver waits,
/// deterministic semantic resolution, per-step safety invariants, and speculative plan cache integration.
public final class ActionRunner {
    private let ax: AXEngine
    private let input: InputEngine
    private let policy: SecurityPolicy
    private let audit: AuditLogger
    private let eventObserver: EventObserver
    private let planCache: PlanCache

    public init(
        ax: AXEngine,
        input: InputEngine,
        policy: SecurityPolicy,
        audit: AuditLogger,
        eventObserver: EventObserver,
        planCache: PlanCache
    ) {
        self.ax = ax
        self.input = input
        self.policy = policy
        self.audit = audit
        self.eventObserver = eventObserver
        self.planCache = planCache
    }

    public struct RunResult {
        public let payload: [String: Any]
        public let isError: Bool
        public let finalEpoch: Int
        public let finalSnapshot: AXSnapshot
        public let hardKilled: Bool
    }

    public static func isMenuRoleOrPath(role: String?, pathHint: String?) -> Bool {
        if let rawRole = role?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !rawRole.isEmpty {
            let norm = rawRole.hasPrefix("ax") ? String(rawRole.dropFirst(2)) : rawRole
            if norm == "menubar" || norm == "menubaritem" || norm == "menuitem" {
                return true
            }
        }
        if let rawPath = pathHint?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           rawPath.hasPrefix("menu") {
            return true
        }
        return false
    }

    public static func stepTargetsMenu(_ step: CompiledStep) -> Bool {
        isMenuRoleOrPath(role: step.target?.role, pathHint: step.target?.pathHint)
    }

    public static func rawStepsTargetMenu(_ raw: Any?) -> Bool {
        guard let arr = raw as? [[String: Any]] else { return false }
        return arr.contains { step in
            guard let target = step["target"] as? [String: Any] else { return false }
            return isMenuRoleOrPath(
                role: target["role"] as? String,
                pathHint: target["path_hint"] as? String
            )
        }
    }

    public func execute(
        rawArgs: [String: Any],
        windowId: CGWindowID,
        pid: pid_t,
        bundleId: String,
        axWindow: AXUIElement,
        initialEpoch: Int,
        initialSnapshot: AXSnapshot,
        imageTransforms: [String: ImageTransform],
        epochProvider: () -> Int,
        epochBumper: () -> Int,
        background: Bool = false,
        webOnly: Bool = false,
        includeMenus: Bool = false,
        topmostWindowProvider: ((GlobalPoint) -> CGWindowID?)? = nil,
        isCancelled: () -> Bool = { false }
    ) throws -> RunResult {
        let isBrowser = AXEngine.isBrowserOrElectron(bundleId)
        let clock = ContinuousClock()
        let runStart = clock.now

        let goal = (rawArgs["goal"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let cacheMode = ((rawArgs["cache_mode"] as? String) ?? "auto").lowercased()
        let providedSteps = try parseSteps(rawArgs["steps"])

        var stepsToRun: [CompiledStep] = providedSteps
        var cacheHit = false
        var cacheDemoted = false
        let initialStateHash = initialSnapshot.stateHash

        if stepsToRun.isEmpty, cacheMode != "bypass", let g = goal, !g.isEmpty {
            if let entry = planCache.lookup(bundleId: bundleId, stateHash: initialStateHash, goal: g) {
                stepsToRun = entry.steps
                cacheHit = true
            } else if cacheMode == "replay_only" {
                throw CUError(
                    .predicateFailed,
                    "No active cached plan matched (bundle_id=\(bundleId), state_hash=\(initialStateHash.prefix(12)), goal='\(g)').",
                    details: ["cache_hit": false, "state_hash": initialStateHash]
                )
            }
        }

        if cacheMode == "replay_only" && !cacheHit {
            throw CUError(
                .predicateFailed,
                "cache_mode='replay_only' requires a matching non-demoted plan cache entry.",
                details: ["cache_hit": false, "state_hash": initialStateHash]
            )
        }

        guard !stepsToRun.isEmpty else {
            throw CUError(.invalidParams, "cu_run requires a non-empty 'steps' array (or a 'goal' matching a cached plan).")
        }

        let effectiveIncludeMenus = includeMenus || stepsToRun.contains { ActionRunner.stepTargetsMenu($0) }

        input.watchdog.beginExecutionWindow()
        defer { input.watchdog.endExecutionWindow() }

        var currentSnap = initialSnapshot
        var currentEpoch = initialEpoch
        var perStepMs: [Double] = []
        var observerWaitTotalMs: Double = 0
        var totalAXMs: Double = 0
        var executedCount = 0
        var stepResults: [[String: Any]] = []

        if cacheHit && effectiveIncludeMenus && !includeMenus {
            let axT0 = clock.now
            currentEpoch = epochBumper()
            currentSnap = ax.captureSnapshot(
                windowId: windowId,
                pid: pid,
                axWindow: axWindow,
                epoch: currentEpoch,
                maxNodes: 200,
                webOnly: webOnly,
                isBrowser: isBrowser,
                includeMenus: true
            )
            totalAXMs += elapsedMs(since: axT0, clock: clock)
        }

        // Bind epoch-0 refs before any mutation so positional ref shifts cannot alias later steps (D2)
        var initialRefBindings: [Int: (node: AXNodeInfo, el: AXUIElement)] = [:]
        for (idx, step) in stepsToRun.enumerated() {
            if let ref = step.ref {
                guard let node = initialSnapshot.nodes.first(where: { $0.ref == ref }),
                      let el = initialSnapshot.elementsByRef[ref] else {
                    if cacheHit, let g = goal, !g.isEmpty {
                        planCache.demote(bundleId: bundleId, stateHash: initialStateHash, goal: g, reason: "step \(idx) stale initial ref '\(ref)'")
                    }
                    throw CUError(.staleRef, "Unknown ref '\(ref)' at epoch \(initialEpoch). Run cu_observe(mode:'ax') first.")
                }
                initialRefBindings[idx] = (node, el)
            }
        }

        func failureResponse(
            error: CUError,
            failedStepIndex: Int,
            failedPredicate: String?,
            latestSnap: AXSnapshot,
            diffLines: [String]
        ) -> RunResult {
            if cacheHit, let g = goal, !g.isEmpty {
                planCache.demote(
                    bundleId: bundleId,
                    stateHash: initialStateHash,
                    goal: g,
                    reason: "step \(failedStepIndex): \(error.code.rawValue) \(failedPredicate ?? error.message)"
                )
                cacheDemoted = true
            }
            let totalMs = elapsedMs(since: runStart, clock: clock)
            let abortDetectMs: Double? = input.watchdog.lastAbortInstant.map { inst in
                let d = inst.duration(to: clock.now)
                return Double(d.components.seconds) * 1000.0 + Double(d.components.attoseconds) / 1e15
            }

            var payload: [String: Any] = [
                "ok": false,
                "error_code": error.code.rawValue,
                "message": error.message,
                "failed_step": failedStepIndex,
                "completed_steps": executedCount,
                "steps_planned": stepsToRun.count,
                "epoch": currentEpoch,
                "cache_hit": cacheHit,
                "cache_demoted": cacheDemoted,
                "state_hash": latestSnap.stateHash,
                "ax_diff": diffLines,
                "ax_lines": latestSnap.nodes.prefix(60).map { $0.compactLine },
                "include_menus": effectiveIncludeMenus,
                "step_results": stepResults,
                "timing": [
                    "total_ms": round3(totalMs),
                    "ax_ms": round3(totalAXMs),
                    "observer_wait_ms": round3(observerWaitTotalMs),
                    "per_step_ms": perStepMs.map { round3($0) },
                    "abort_callback_to_return_ms": abortDetectMs.map { round3($0) } as Any
                ]
            ]
            if let pred = failedPredicate {
                payload["failed_predicate"] = pred
            }
            if !error.details.isEmpty {
                payload["details"] = error.details
            }
            return RunResult(
                payload: payload,
                isError: true,
                finalEpoch: currentEpoch,
                finalSnapshot: latestSnap,
                hardKilled: error.code == .sessionReleased
            )
        }

        for (stepIdx, step) in stepsToRun.enumerated() {
            let stepStart = clock.now
            do {
                // 1. Pre-step cancellation, hardware watchdog & policy checks
                if isCancelled() {
                    throw CUError(.cancelled, "cu_run cancelled by client request at step \(stepIdx).")
                }
                try input.watchdog.checkForUserTakeover()
                let winDesc = try ax.refreshWindowDescriptor(windowId: windowId, pid: pid, axWindow: axWindow, policy: policy)
                input.watchdog.updateScopedFrame(winDesc.frame)
                if let sensitive = SecurityPolicy.sensitiveWindowReason(title: winDesc.title, url: currentSnap.urlHint) {
                    throw CUError(.needsHuman, sensitive)
                }
                currentEpoch = epochProvider()

                let action = step.action.lowercased()
                let obsSeqBefore = eventObserver.currentSequence()
                var method = action
                var targetSummary = action

                // Resolve target element if needed
                var resolvedNode: AXNodeInfo?
                var resolvedEl: AXUIElement?

                if action == "click" || action == "type" || action == "scroll" {
                    if let ref = step.ref {
                        guard let binding = initialRefBindings[stepIdx] else {
                            throw CUError(.staleRef, "Missing initial binding for ref '\(ref)'.")
                        }
                        let resolved = try resolveInitialBinding(
                            ref: ref,
                            template: binding.node,
                            initialEl: binding.el,
                            currentSnap: currentSnap,
                            isFirstMutation: stepIdx == 0,
                            windowId: windowId,
                            pid: pid,
                            axWindow: axWindow,
                            webOnly: webOnly,
                            isBrowser: isBrowser,
                            includeMenus: effectiveIncludeMenus,
                            epochBumper: epochBumper
                        )
                        resolvedNode = resolved.node
                        resolvedEl = resolved.el
                        currentSnap = resolved.updatedSnap
                        currentEpoch = currentSnap.epoch
                    } else if let targetSpec = step.target {
                        // currentSnap is already up to date (initialSnapshot at step 0, or afterSnap from step k-1)
                        let match = AXEngine.resolveSemanticTarget(
                            role: targetSpec.role,
                            label: targetSpec.label,
                            contains: targetSpec.contains,
                            pathHint: targetSpec.pathHint,
                            in: currentSnap
                        )
                        switch match {
                        case .matched(let node, let el):
                            resolvedNode = node
                            resolvedEl = el
                        case .ambiguous(let cands):
                            throw CUError(
                                .ambiguousTarget,
                                "Semantic target matched \(cands.count) elements; refusing to guess.",
                                details: ["candidates": cands.prefix(5).map { $0.compactLine }]
                            )
                        case .notFound:
                            // Re-snapshot once in case an async UI mutation just added the target
                            let axT0 = clock.now
                            currentEpoch = epochBumper()
                            let freshSnap = ax.captureSnapshot(windowId: windowId, pid: pid, axWindow: axWindow, epoch: currentEpoch, maxNodes: 200, webOnly: webOnly, isBrowser: isBrowser, includeMenus: effectiveIncludeMenus)
                            totalAXMs += elapsedMs(since: axT0, clock: clock)
                            currentSnap = freshSnap
                            switch AXEngine.resolveSemanticTarget(
                                role: targetSpec.role,
                                label: targetSpec.label,
                                contains: targetSpec.contains,
                                pathHint: targetSpec.pathHint,
                                in: freshSnap
                            ) {
                            case .matched(let node, let el):
                                resolvedNode = node
                                resolvedEl = el
                            case .ambiguous(let cands):
                                throw CUError(
                                    .ambiguousTarget,
                                    "Semantic target matched \(cands.count) elements; refusing to guess.",
                                    details: ["candidates": cands.prefix(5).map { $0.compactLine }]
                                )
                            case .notFound:
                                throw CUError(
                                    .predicateFailed,
                                    "Target not found: role=\(targetSpec.role ?? "*") label=\(targetSpec.label ?? targetSpec.contains ?? "*")",
                                    details: ["predicate": "target_exists"]
                                )
                            }
                        }
                    }
                }

                // 2. Execute single step safely
                switch action {
                case "click":
                    let buttonRaw = (step.button ?? "left").lowercased()
                    guard let button = MouseButtonType(rawValue: buttonRaw) else {
                        throw CUError(.invalidParams, "Invalid button '\(buttonRaw)'.")
                    }
                    let count = max(1, min(3, step.count ?? 1))
                    let modFlags = try KeyMap.parseModifiers(step.mods ?? [])
                    let preferAX = step.preferAX ?? true

                    if let node = resolvedNode, let el = resolvedEl {
                        if let destructive = SecurityPolicy.destructiveActionReason(label: node.bestLabel, keyCombo: nil) {
                            throw CUError(.confirmRequired, destructive, details: ["label": node.bestLabel])
                        }
                        targetSummary = "\(node.ref) (\(node.bestLabel.isEmpty ? node.role : node.bestLabel))"
                        if preferAX && button == .left && count == 1 && modFlags.isEmpty,
                           let axMethod = ax.performPrimaryAXAction(el, availableActions: node.actions) {
                            method = axMethod
                            input.watchdog.markSyntheticEvent()
                        } else if background {
                            throw CUError(.invalidParams, "Step \(stepIdx) click fallback to CGEvent requires foreground focus; re-scope with background: false or target an AXPress control.")
                        } else {
                            let pt = node.frame.center
                            guard winDesc.frame.contains(pt, tolerance: 1.5) else {
                                throw CUError(.outOfBounds, "Target outside scoped window.")
                            }
                            try input.ensureFocusedForHID(pid: pid, axWindow: axWindow)
                            try CUSession.validatePointUnoccluded(point: pt, expectedWindowId: windowId, topmostWindowProvider: topmostWindowProvider)
                            try input.click(at: pt, button: button, count: count, modifiers: modFlags, restoreCursor: true)
                            method = "cgevent_at_ref"
                        }
                    } else if let imgId = step.imageId, let px = step.x, let py = step.y {
                        if background {
                            throw CUError(.invalidParams, "Step \(stepIdx) pixel coordinate clicks require foreground focus; re-scope with background: false.")
                        }
                        guard let transform = imageTransforms[imgId] else {
                            throw CUError(.staleImage, "Unknown or expired image_id '\(imgId)'.")
                        }
                        let pt = try transform.toGlobal(
                            CoordinateSpace.imagePoint(x: px, y: py),
                            currentWindowId: winDesc.windowId,
                            currentWindowFrame: winDesc.frame,
                            currentEpoch: currentEpoch
                        )
                        targetSummary = "pixel(\(Int(px)),\(Int(py)))"
                        try input.ensureFocusedForHID(pid: pid, axWindow: axWindow)
                        try CUSession.validatePointUnoccluded(point: pt, expectedWindowId: windowId, topmostWindowProvider: topmostWindowProvider)
                        try input.click(at: pt, button: button, count: count, modifiers: modFlags, restoreCursor: true)
                        method = "cgevent_pixel"
                    } else {
                        throw CUError(.invalidParams, "Step \(stepIdx) 'click' requires ref, target, or {image_id, x, y}.")
                    }

                case "type":
                    guard let text = step.text else {
                        throw CUError(.invalidParams, "Step \(stepIdx) 'type' requires 'text'.")
                    }
                    if resolvedNode == nil, let fRef = currentSnap.focusRef {
                        resolvedNode = currentSnap.nodes.first(where: { $0.ref == fRef })
                        resolvedEl = currentSnap.elementsByRef[fRef]
                    }
                    if let node = resolvedNode, node.isSecret {
                        throw CUError(.secretFieldBlocked, "Refusing to type into secret field \(node.ref) (\(node.bestLabel)).")
                    }
                    let mode = (step.mode ?? "auto").lowercased()
                    try InputEngine.validateTypeMode(mode, background: background)
                    let clearFirst = step.clearFirst ?? false
                    targetSummary = resolvedNode.map { "\($0.ref) (\($0.bestLabel))" } ?? "focused"

                    var bgFocused = false
                    if background {
                        if let el = resolvedEl {
                            bgFocused = ax.performFocus(el) || ax.isElementFocused(el)
                        }
                    } else if let node = resolvedNode, let el = resolvedEl {
                        if !ax.performFocus(el) && node.frame.width >= 4 {
                            try input.ensureFocusedForHID(pid: pid, axWindow: axWindow)
                            try input.click(at: node.frame.center, button: .left, count: 1, modifiers: [], restoreCursor: true)
                        } else {
                            try input.ensureFocusedForHID(pid: pid, axWindow: axWindow)
                        }
                    } else {
                        try input.ensureFocusedForHID(pid: pid, axWindow: axWindow)
                    }

                    // Try verified AXSetValue atomically first in `auto` mode even when clearFirst=true.
                    var usedAutoSetValue = false
                    if mode == "auto", let el = resolvedEl {
                        var settable = DarwinBoolean(false)
                        if AXUIElementIsAttributeSettable(el, kAXValueAttribute as CFString, &settable) == .success, settable.boolValue,
                           ax.performSetValue(el, text: text),
                           let val = ax.readValue(el), val == text {
                            usedAutoSetValue = true
                            method = "ax_set_value"
                        }
                    }

                    if !usedAutoSetValue && clearFirst {
                        if background {
                            guard bgFocused else {
                                throw CUError(.actionFailed, "Step \(stepIdx) background clear_first refused: target element did not accept AX focus.")
                            }
                            try input.sendKeyComboBackground(pid: pid, combo: "cmd+a")
                            usleep(12_000)
                            try input.sendKeyComboBackground(pid: pid, combo: "delete")
                            usleep(12_000)
                        } else {
                            try input.pressKeyCombo("cmd+a")
                            usleep(12_000)
                            try input.pressKeyCombo("delete")
                            usleep(12_000)
                        }
                    }

                    if !usedAutoSetValue {
                        switch mode {
                        case "set_value":
                            guard let el = resolvedEl, ax.performSetValue(el, text: text) else {
                                throw CUError(.actionFailed, "AXSetValue failed in step \(stepIdx).")
                            }
                            method = "ax_set_value"
                        case "keys":
                            if background {
                                try input.typeUnicodeTextBackground(pid: pid, text)
                                method = "post_to_pid_keys"
                            } else {
                                try input.typeUnicodeText(text)
                                method = "cgevent_keys"
                            }
                        case "paste":
                            try input.pasteTextPreservingClipboard(text)
                            method = "paste_clipboard_restored"
                        case "auto":
                            if background {
                                try input.typeUnicodeTextBackground(pid: pid, text)
                                method = "post_to_pid_keys"
                            } else {
                                let needsPaste = text.count > 48 || text.contains("\n") || !text.unicodeScalars.allSatisfy({ $0.isASCII })
                                if needsPaste {
                                    try input.pasteTextPreservingClipboard(text)
                                    method = "paste_clipboard_restored"
                                } else {
                                    try input.typeUnicodeText(text)
                                    method = "cgevent_keys"
                                }
                            }
                        default:
                            throw CUError(.invalidParams, "Invalid type mode '\(mode)'.")
                        }
                    }

                case "key":
                    guard let combo = step.combo, !combo.isEmpty else {
                        throw CUError(.invalidParams, "Step \(stepIdx) 'key' requires 'combo'.")
                    }
                    if let destructive = SecurityPolicy.destructiveActionReason(label: nil, keyCombo: combo) {
                        throw CUError(.confirmRequired, destructive, details: ["combo": combo])
                    }
                    let repCount = step.repeat ?? 1
                    if background {
                        try input.sendKeyComboBackground(pid: pid, combo: combo, repeatCount: repCount)
                        method = "post_to_pid_key"
                    } else {
                        try input.ensureFocusedForHID(pid: pid, axWindow: axWindow)
                        try input.pressKeyCombo(combo, repeatCount: repCount)
                        method = "cgevent_key"
                    }
                    targetSummary = combo

                case "scroll":
                    let dx = Int32(step.dx ?? 0)
                    let dy = Int32(step.dy ?? -240)
                    let pt: GlobalPoint
                    if let nodePt = resolvedNode?.frame.center {
                        pt = nodePt
                    } else if let sx = step.x, let sy = step.y {
                        let cand = CoordinateSpace.globalPoint(x: sx, y: sy)
                        guard winDesc.frame.contains(cand, tolerance: 1.5) else {
                            throw CUError(.outOfBounds, "Scroll target (\(Int(cand.x)), \(Int(cand.y))) lies outside scoped window frame \(winDesc.frame.toArray()).")
                        }
                        pt = cand
                    } else {
                        pt = winDesc.frame.center
                    }
                    if background {
                        try input.scrollBackground(pid: pid, dx: dx, dy: dy, at: pt)
                        method = "post_to_pid_scroll"
                    } else {
                        try input.ensureFocusedForHID(pid: pid, axWindow: axWindow)
                        try input.scroll(at: pt, dx: dx, dy: dy, restoreCursor: true)
                        method = "cgevent_scroll"
                    }
                    targetSummary = "dx=\(dx) dy=\(dy)"

                case "wait", "assert":
                    method = action
                    targetSummary = step.expect?.text ?? step.expect?.titleContains ?? action

                default:
                    throw CUError(.invalidParams, "Unsupported cu_run step action '\(step.action)'.")
                }

                // 3. Post-action focus-escape guard (S3; foreground only)
                if !background {
                    try checkFocusNotEscaped()
                }

                // 4. Event-driven AXObserver wakeup (zero blind usleep(120_000)!)
                let obsBudget = step.expect?.timeoutMs ?? ((action == "wait" || action == "assert") ? 1500 : 12)
                if action != "assert" && eventObserver.isRunning {
                    let obsRes = eventObserver.waitForNotification(since: obsSeqBefore, timeoutMs: min(obsBudget, 20))
                    observerWaitTotalMs += obsRes.elapsedMs
                }

                // Check watchdog right after action delivery
                try input.watchdog.checkForUserTakeover()

                // 5. Re-snapshot & verify optional `expect` predicate
                let axT1 = clock.now
                currentEpoch = epochBumper()
                var afterSnap = ax.captureSnapshot(windowId: windowId, pid: pid, axWindow: axWindow, epoch: currentEpoch, maxNodes: 200, webOnly: webOnly, isBrowser: isBrowser, includeMenus: effectiveIncludeMenus)
                totalAXMs += elapsedMs(since: axT1, clock: clock)

                if let exp = step.expect {
                    let existsId = exp.refExists.flatMap { AXEngine.resolveRefIdentity($0, in: currentSnap) }
                    let goneId = exp.refGone.flatMap { AXEngine.resolveRefIdentity($0, in: currentSnap) }
                    let deadline = Date().addingTimeInterval(Double(max(20, min(10_000, exp.timeoutMs ?? 800))) / 1000.0)
                    var predCheck = checkExpect(exp, targetNode: resolvedNode, existsIdentity: existsId, goneIdentity: goneId, in: afterSnap)
                    while !predCheck.satisfied && Date() < deadline {
                        try input.watchdog.checkForUserTakeover()
                        if !background {
                            try checkFocusNotEscaped()
                        }
                        let seqNow = eventObserver.currentSequence()
                        if eventObserver.isRunning {
                            let w = eventObserver.waitForNotification(since: seqNow, timeoutMs: 10)
                            observerWaitTotalMs += w.elapsedMs
                        } else {
                            usleep(8_000)
                        }
                        let tPoll = clock.now
                        currentEpoch = epochBumper()
                        afterSnap = ax.captureSnapshot(windowId: windowId, pid: pid, axWindow: axWindow, epoch: currentEpoch, maxNodes: 200, webOnly: webOnly, isBrowser: isBrowser, includeMenus: effectiveIncludeMenus)
                        totalAXMs += elapsedMs(since: tPoll, clock: clock)
                        predCheck = checkExpect(exp, targetNode: resolvedNode, existsIdentity: existsId, goneIdentity: goneId, in: afterSnap)
                    }

                    if !predCheck.satisfied {
                        let diffLines = AXEngine.diff(before: currentSnap, after: afterSnap, cap: 25)
                        audit.record(tool: "cu_run_step", windowId: windowId, bundleId: bundleId, ok: false, method: method, errorCode: CUErrorCode.predicateFailed.rawValue, targetSummary: targetSummary)
                        executedCount += 1
                        return failureResponse(
                            error: CUError(.predicateFailed, "Step \(stepIdx) predicate failed: \(predCheck.reason ?? "unmatched")", details: ["predicate": predCheck.reason ?? ""]),
                            failedStepIndex: stepIdx,
                            failedPredicate: predCheck.reason,
                            latestSnap: afterSnap,
                            diffLines: diffLines
                        )
                    }
                }

                // Step fully verified!
                executedCount += 1
                let stepMs = elapsedMs(since: stepStart, clock: clock)
                perStepMs.append(stepMs)
                let stepDiff = AXEngine.diff(before: currentSnap, after: afterSnap, cap: 8)
                currentSnap = afterSnap

                audit.record(
                    tool: "cu_run_step",
                    windowId: windowId,
                    bundleId: bundleId,
                    ok: true,
                    method: method,
                    targetSummary: targetSummary,
                    extra: ["step": stepIdx, "ms": round3(stepMs)]
                )
                stepResults.append([
                    "step": stepIdx,
                    "action": action,
                    "method": method,
                    "target": targetSummary,
                    "ms": round3(stepMs),
                    "changed": stepDiff
                ])
            } catch let err as CUError {
                let axT = clock.now
                currentEpoch = epochBumper()
                let latestSnap = ax.captureSnapshot(windowId: windowId, pid: pid, axWindow: axWindow, epoch: currentEpoch, maxNodes: 200, webOnly: webOnly, isBrowser: isBrowser, includeMenus: effectiveIncludeMenus)
                totalAXMs += elapsedMs(since: axT, clock: clock)
                let diffLines = AXEngine.diff(before: currentSnap, after: latestSnap, cap: 25)
                audit.record(tool: "cu_run_step", windowId: windowId, bundleId: bundleId, ok: false, method: step.action, errorCode: err.code.rawValue, targetSummary: err.message)
                return failureResponse(
                    error: err,
                    failedStepIndex: stepIdx,
                    failedPredicate: err.details["predicate"] as? String,
                    latestSnap: latestSnap,
                    diffLines: diffLines
                )
            }
        }

        // All steps succeeded! Record/promote plan cache if goal provided & cache_mode != bypass
        // Only cache from unfiltered snapshots and when either a cache hit succeeded or steps carry predicates/multi-step structure.
        var cachedStored = false
        if !initialSnapshot.isFiltered, cacheMode != "bypass", let g = goal, !g.isEmpty {
            let hasPredicate = stepsToRun.contains { $0.expect != nil }
            if cacheHit || hasPredicate || stepsToRun.count >= 2 {
                planCache.recordSuccess(bundleId: bundleId, stateHash: initialStateHash, goal: g, steps: stepsToRun)
                cachedStored = true
            }
        }

        let totalMs = elapsedMs(since: runStart, clock: clock)
        let overallDiff = AXEngine.diff(before: initialSnapshot, after: currentSnap, cap: 25)
        let payload: [String: Any] = [
            "ok": true,
            "steps_planned": stepsToRun.count,
            "steps_executed": executedCount,
            "epoch_before": initialEpoch,
            "epoch_after": currentEpoch,
            "cache_hit": cacheHit,
            "cache_stored": cachedStored,
            "state_hash_before": initialStateHash,
            "state_hash_after": currentSnap.stateHash,
            "changed": overallDiff,
            "include_menus": effectiveIncludeMenus,
            "step_results": stepResults,
            "timing": [
                "total_ms": round3(totalMs),
                "ax_ms": round3(totalAXMs),
                "observer_wait_ms": round3(observerWaitTotalMs),
                "per_step_ms": perStepMs.map { round3($0) }
            ]
        ]
        return RunResult(
            payload: payload,
            isError: false,
            finalEpoch: currentEpoch,
            finalSnapshot: currentSnap,
            hardKilled: false
        )
    }

    // MARK: - Helpers

    private func checkFocusNotEscaped() throws {
        if let front = ax.frontmostAppInfo() {
            let exe = SecurityPolicy.executablePath(for: front.pid)
            if let denied = policy.deniedReason(
                pid: front.pid,
                bundleId: front.bundleId,
                appName: front.appName,
                executablePath: exe,
                checkAncestry: true
            ) {
                throw CUError(
                    .focusEscapedToDeniedApp,
                    "Post-action focus escaped into denied app '\(front.appName)' (\(front.bundleId)): \(denied).",
                    details: ["frontmost_bundle_id": front.bundleId, "frontmost_pid": Int(front.pid)]
                )
            }
        }
    }

    private func resolveInitialBinding(
        ref: String,
        template: AXNodeInfo,
        initialEl: AXUIElement,
        currentSnap: AXSnapshot,
        isFirstMutation: Bool,
        windowId: CGWindowID,
        pid: pid_t,
        axWindow: AXUIElement,
        webOnly: Bool,
        isBrowser: Bool,
        includeMenus: Bool = false,
        epochBumper: () -> Int
    ) throws -> (node: AXNodeInfo, el: AXUIElement, updatedSnap: AXSnapshot) {
        if isFirstMutation && ax.isElementAlive(initialEl) {
            return (template, initialEl, currentSnap)
        }

        // Verify by CFEqual identity in currentSnap so detached views or positional ref shifts are caught cleanly
        if let matchedEntry = currentSnap.elementsByRef.first(where: { CFEqual($0.value, initialEl) }),
           let matchedNode = currentSnap.nodes.first(where: { $0.ref == matchedEntry.key }) {
            return (matchedNode, matchedEntry.value, currentSnap)
        }

        // Element was destroyed/rebuilt mid-batch (D2): re-resolve semantically on a fresh snapshot
        let newEpoch = epochBumper()
        let freshSnap = ax.captureSnapshot(windowId: windowId, pid: pid, axWindow: axWindow, epoch: newEpoch, maxNodes: 200, webOnly: webOnly, isBrowser: isBrowser, includeMenus: includeMenus)
        if let matchedEntry = freshSnap.elementsByRef.first(where: { CFEqual($0.value, initialEl) }),
           let matchedNode = freshSnap.nodes.first(where: { $0.ref == matchedEntry.key }) {
            return (matchedNode, matchedEntry.value, freshSnap)
        }

        let label = template.bestLabel.isEmpty ? nil : template.bestLabel
        let match = AXEngine.resolveSemanticTarget(
            role: template.role,
            label: label,
            contains: nil,
            pathHint: template.pathTag,
            in: freshSnap
        )
        switch match {
        case .matched(let node, let maybeEl):
            guard let el = maybeEl else {
                throw CUError(.staleRef, "Re-resolved ref '\(ref)' has no AXUIElement handle.")
            }
            return (node, el, freshSnap)
        case .ambiguous(let cands):
            throw CUError(
                .ambiguousTarget,
                "Ref '\(ref)' was invalidated and re-resolution matched \(cands.count) ambiguous elements; refusing to click.",
                details: ["ref": ref, "candidates": cands.prefix(5).map { $0.compactLine }]
            )
        case .notFound:
            throw CUError(.predicateFailed, "Ref '\(ref)' (\(template.role) \"\(template.bestLabel)\") disappeared mid-batch.", details: ["predicate": "ref_rebind:\(ref)"])
        }
    }

    private func checkExpect(
        _ exp: StepExpectSpec,
        targetNode: AXNodeInfo?,
        existsIdentity: (element: AXUIElement?, fingerprint: String)?,
        goneIdentity: (element: AXUIElement?, fingerprint: String)?,
        in snap: AXSnapshot
    ) -> (satisfied: Bool, reason: String?) {
        if let text = exp.text, !text.isEmpty {
            if !AXEngine.snapshotContainsText(text, in: snap) {
                return (false, "expect.text '\(text)' not found")
            }
        }
        if let valEq = exp.valueEquals {
            if let t = targetNode,
               let matching = snap.nodes.first(where: { $0.fingerprint == t.fingerprint }) ?? snap.nodes.first(where: { $0.bestLabel == t.bestLabel && $0.role == t.role }) {
                if matching.valueText != valEq {
                    return (false, "expect.value_equals '\(valEq)' (got '\(matching.valueText)')")
                }
            } else {
                let anyMatch = snap.nodes.contains { !$0.isSecret && $0.valueText == valEq }
                if !anyMatch {
                    return (false, "expect.value_equals '\(valEq)' not matched")
                }
            }
        }
        if let rExists = exp.refExists, !rExists.isEmpty {
            if !AXEngine.snapshotContainsIdentity(existsIdentity, refFallback: rExists, in: snap) {
                return (false, "expect.ref_exists '\(rExists)' missing")
            }
        }
        if let rGone = exp.refGone, !rGone.isEmpty {
            if AXEngine.snapshotContainsIdentity(goneIdentity, refFallback: rGone, in: snap) {
                return (false, "expect.ref_gone '\(rGone)' still present")
            }
        }
        if let titleSub = exp.titleContains, !titleSub.isEmpty {
            if !snap.windowTitle.lowercased().contains(titleSub.lowercased()) {
                return (false, "expect.title_contains '\(titleSub)' (got '\(snap.windowTitle)')")
            }
        }
        return (true, nil)
    }

    private func parseSteps(_ raw: Any?) throws -> [CompiledStep] {
        guard let arr = raw as? [[String: Any]] else {
            if raw == nil { return [] }
            throw CUError(.invalidParams, "'steps' must be an array of step objects.")
        }
        let data = try JSONSerialization.data(withJSONObject: arr)
        return try JSONDecoder().decode([CompiledStep].self, from: data)
    }

    private func elapsedMs(since start: ContinuousClock.Instant, clock: ContinuousClock) -> Double {
        let d = start.duration(to: clock.now)
        return Double(d.components.seconds) * 1000.0 + Double(d.components.attoseconds) / 1e15
    }

    private func round3(_ v: Double) -> Double {
        (v * 1000.0).rounded() / 1000.0
    }
}
