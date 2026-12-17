import Foundation

/// Stdio JSON-RPC 2.0 MCP Server implementation with zero external dependencies.
public final class MCPServer {
    public static let protocolVersion = "2024-11-05"
    public static let serverName = "agy-cu"
    public static let serverVersion = "2.3.0"

    private let session: CUSession

    public init(session: CUSession = CUSession()) {
        self.session = session
    }

    public static var toolDefinitions: [[String: Any]] {
        [
            [
                "name": "cu_status",
                "description": "Report live Accessibility and Screen Recording permissions, active degradation tier, connected displays, frontmost app, and current scoped session state.",
                "inputSchema": [
                    "type": "object",
                    "properties": [:] as [String: Any]
                ]
            ],
            [
                "name": "cu_apps",
                "description": "List visible on-screen windows (with window_id, bundle_id, frame, and policy status) or open a permitted application by bundle_id/app_name.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "action": ["type": "string", "enum": ["list", "open"], "description": "List windows or launch an allowed app."],
                        "bundle_id": ["type": "string", "description": "Bundle identifier (required for open unless app_name given)."],
                        "app_name": ["type": "string", "description": "Application display name for open."]
                    ],
                    "required": ["action"]
                ]
            ],
            [
                "name": "cu_scope",
                "description": "Bind the session to a single permitted window (by window_id or bundle_id), arm the human-takeover watchdog, and capture an initial AX snapshot.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "window_id": ["type": "integer", "description": "Target CGWindowID from cu_apps."],
                        "bundle_id": ["type": "string", "description": "Fallback bundle_id to pick the frontmost/first window."],
                        "focus": ["type": "boolean", "description": "Bring window to front (default true; forced false when background=true)."],
                        "background": ["type": "boolean", "description": "Enable Claude-style Background Coexistence Mode: drive the target window via AX/postToPid without moving your cursor or aborting when you click/type in other apps."]
                    ]
                ]
            ],
            [
                "name": "cu_observe",
                "description": "Observe the scoped window via AX semantic tree (primary, emits stable refs e1..eN), window/ROI ScreenCaptureKit image (with secret fields blacked out and optional coordinate grid), Apple Vision OCR, or both.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "mode": ["type": "string", "enum": ["ax", "image", "ocr", "both"], "description": "Observation channel (default 'ax')."],
                        "window_id": ["type": "integer", "description": "Optional window_id to scope before observing."],
                        "image_id": ["type": "string", "description": "Prior image_id when zooming into a pixel region."],
                        "region": [
                            "type": "array",
                            "items": ["type": "number"],
                            "description": "Zoom ROI [x, y, width, height] in image_id pixels (or window points if image_id omitted)."
                        ],
                        "query": ["type": "string", "description": "Case-insensitive filter over AX role/title/value."],
                        "max_nodes": ["type": "integer", "description": "Max AX nodes to emit (default 150, max 400)."],
                        "verbose": ["type": "boolean", "description": "Include non-interactive labelled AX containers."],
                        "grid": ["type": "boolean", "description": "Overlay a coordinate ruler grid in returned image pixel space."],
                        "format": ["type": "string", "enum": ["jpeg", "png"], "description": "Image encoding (default jpeg)."],
                        "inline_image": ["type": "boolean", "description": "Attach MCP image content block alongside image_path (default true)."],
                        "enable_enhanced_ui": ["type": "boolean", "description": "Set AXEnhancedUserInterface for Chromium/Electron apps."],
                        "web_only": ["type": "boolean", "description": "Jump straight into AXWebArea web content (skipping browser toolbar chrome) with deeper DOM traversal."]
                    ]
                ]
            ],
            [
                "name": "cu_click",
                "description": "Click an AX ref (tries direct AXPress first, then CGEvent fallback) or an exact {image_id, x, y} pixel point from the latest image. Returns post-action AX diff.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "ref": ["type": "string", "description": "Target AX ref from cu_observe (preferred)."],
                        "image_id": ["type": "string", "description": "Latest image_id when clicking by pixel."],
                        "x": ["type": "number", "description": "Pixel X inside image_id."],
                        "y": ["type": "number", "description": "Pixel Y inside image_id."],
                        "button": ["type": "string", "enum": ["left", "right", "middle"]],
                        "count": ["type": "integer", "description": "Click count 1..3 (default 1)."],
                        "mods": ["type": "array", "items": ["type": "string"], "description": "Modifiers: cmd, shift, opt, ctrl."],
                        "prefer_ax": ["type": "boolean", "description": "Use AXPress before CGEvent (default true)."]
                    ]
                ]
            ],
            [
                "name": "cu_type",
                "description": "Type text into a target AX ref or the focused element (auto tries verified AXSetValue, then Unicode CGEvent keys or clipboard-preserving paste). Always blocks AXSecureTextField/secret fields.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "text": ["type": "string", "description": "Text to enter."],
                        "ref": ["type": "string", "description": "Optional AX ref to focus/target."],
                        "mode": ["type": "string", "enum": ["auto", "set_value", "keys", "paste"]],
                        "clear_first": ["type": "boolean", "description": "Select-all and delete before typing."]
                    ],
                    "required": ["text"]
                ]
            ],
            [
                "name": "cu_key",
                "description": "Send a keyboard shortcut or key press (e.g. 'cmd+s', 'return', 'escape', 'cmd+shift+p') to the scoped window and return post-action AX diff.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "combo": ["type": "string", "description": "Key combination like 'cmd+s' or 'return'."],
                        "repeat": ["type": "integer", "description": "Repeat count 1..20 (default 1)."]
                    ],
                    "required": ["combo"]
                ]
            ],
            [
                "name": "cu_scroll",
                "description": "Scroll at a target AX ref, {image_id, x, y}, window-bounded {x, y}, or scoped window center and return post-action AX diff.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "ref": ["type": "string"],
                        "image_id": ["type": "string"],
                        "x": ["type": "number"],
                        "y": ["type": "number"],
                        "dx": ["type": "integer", "description": "Horizontal scroll pixels."],
                        "dy": ["type": "integer", "description": "Vertical scroll pixels (negative scrolls down, default -240)."]
                    ]
                ]
            ],
            [
                "name": "cu_drag",
                "description": "Drag from one AX ref or image pixel coordinate to another within the scoped window and return post-action AX diff.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "from_ref": ["type": "string"],
                        "from_image_id": ["type": "string"],
                        "from_x": ["type": "number"],
                        "from_y": ["type": "number"],
                        "to_ref": ["type": "string"],
                        "to_image_id": ["type": "string"],
                        "to_x": ["type": "number"],
                        "to_y": ["type": "number"],
                        "duration_ms": ["type": "integer"]
                    ]
                ]
            ],
            [
                "name": "cu_wait",
                "description": "Poll the scoped window's AX tree until text appears, a ref appears/disappears, the window title matches, or UI settles (idle_ms), avoiding fixed sleeps.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "text": ["type": "string"],
                        "ref_exists": ["type": "string"],
                        "ref_gone": ["type": "string"],
                        "window_title_contains": ["type": "string"],
                        "idle_ms": ["type": "integer"],
                        "timeout_ms": ["type": "integer"],
                        "poll_ms": ["type": "integer"]
                    ]
                ]
            ],
            [
                "name": "cu_run",
                "description": "Execute a transactional multi-step micro-program locally at OS speed with event-driven AXObserver waits, per-step safety invariants, post-step expect predicates, single-payload failure recovery, and speculative plan caching by (bundle_id, state_hash, goal).",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "goal": ["type": "string", "description": "Optional goal label for speculative plan caching/replay."],
                        "cache_mode": ["type": "string", "enum": ["auto", "replay_only", "bypass"], "description": "Plan cache policy (default 'auto')."],
                        "steps": [
                            "type": "array",
                            "description": "Ordered UI steps (action: click|type|key|scroll|wait|assert) with ref or semantic target {role,label,contains,path_hint} and optional expect predicate.",
                            "items": [
                                "type": "object",
                                "properties": [
                                    "action": ["type": "string", "enum": ["click", "type", "key", "scroll", "wait", "assert"]],
                                    "ref": ["type": "string"],
                                    "target": [
                                        "type": "object",
                                        "properties": [
                                            "role": ["type": "string"],
                                            "label": ["type": "string"],
                                            "contains": ["type": "string"],
                                            "path_hint": ["type": "string"]
                                        ]
                                    ],
                                    "image_id": ["type": "string"],
                                    "x": ["type": "number"],
                                    "y": ["type": "number"],
                                    "button": ["type": "string"],
                                    "count": ["type": "integer"],
                                    "mods": ["type": "array", "items": ["type": "string"]],
                                    "prefer_ax": ["type": "boolean"],
                                    "text": ["type": "string"],
                                    "mode": ["type": "string"],
                                    "clear_first": ["type": "boolean"],
                                    "combo": ["type": "string"],
                                    "repeat": ["type": "integer"],
                                    "dx": ["type": "integer"],
                                    "dy": ["type": "integer"],
                                    "expect": [
                                        "type": "object",
                                        "properties": [
                                            "text": ["type": "string"],
                                            "value_equals": ["type": "string"],
                                            "ref_exists": ["type": "string"],
                                            "ref_gone": ["type": "string"],
                                            "title_contains": ["type": "string"],
                                            "timeout_ms": ["type": "integer"]
                                        ]
                                    ]
                                ],
                                "required": ["action"]
                            ]
                        ]
                    ]
                ]
            ],
            [
                "name": "cu_chrome",
                "description": "Direct Chrome browser bridge (Tier 2): list/focus/open background tabs, navigate to https/http URLs (with optional wait_ready), extract structured article/page + Shadow DOM content (extract_page), capture password/payment-redacted DOM element snapshots (with Shadow DOM traversal), run synchronous JS, or attach local files directly into <input type=\"file\"> via DataTransfer without opening NSOpenPanel or stealing focus (upload_file).",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "action": ["type": "string", "enum": ["tabs", "focus_tab", "new_tab", "navigate", "dom_snapshot", "extract_page", "eval", "upload_file"], "description": "Chrome bridge action."],
                        "window_index": ["type": "integer", "minimum": 1, "description": "1-based Chrome window index (works across focus_tab, new_tab, navigate, dom_snapshot, extract_page, eval, upload_file to avoid stealing focus)."],
                        "tab_index": ["type": "integer", "minimum": 1, "description": "1-based tab index within window (works across focus_tab, navigate, dom_snapshot, extract_page, eval, upload_file without switching active tab)."],
                        "tab_id": ["type": "integer", "minimum": 1, "description": "Persistent Chrome tab_id from tabs/new_tab (immune to window z-order shifts or tab insertions)."],
                        "expected_url_contains": ["type": "string", "description": "Optional fail-closed guard asserting the resolved tab URL contains this substring before acting."],
                        "url_contains": ["type": "string", "description": "Case-insensitive substring matching accessible tab URL or title (for focus_tab)."],
                        "background": ["type": "boolean", "description": "When true on focus_tab or new_tab, preserves active tab/window focus without raising Chrome or scrambling window_index."],
                        "url": ["type": "string", "description": "Explicit http:// or https:// URL (required for navigate and new_tab)."],
                        "wait_ready": ["type": "boolean", "description": "When navigating or opening new_tab, wait until document.readyState === 'complete' before returning."],
                        "timeout_ms": ["type": "integer", "minimum": 500, "maximum": 30000, "description": "Wait timeout in ms for wait_ready (default 8000)."],
                        "js": ["type": "string", "description": "Single synchronous JS expression/IIFE (required for eval; cookie/storage/network/password selectors blocked)."],
                        "max_elements": ["type": "integer", "minimum": 10, "maximum": 300, "description": "Max visible interactive DOM elements to return in dom_snapshot (default 120, range 10..300)."],
                        "path": ["type": "string", "description": "Local non-sensitive file path to populate into Chrome <input type=\"file\"> (required for upload_file)."],
                        "selector": ["type": "string", "description": "Optional CSS selector for target <input type=\"file\"> (searched across document and open Shadow DOM)."],
                        "trigger_selector": ["type": "string", "description": "Optional CSS selector for upload button/trigger to click while intercepting HTMLInputElement.prototype.click so Chrome never opens NSOpenPanel."],
                        "drop_selector": ["type": "string", "description": "Optional CSS selector for a drag-and-drop upload zone to receive synthetic dragenter/dragover/drop events with a File DataTransfer."]
                    ],
                    "required": ["action"]
                ]
            ],
            [
                "name": "cu_file_pick",
                "description": "Attach a local file inside an open macOS NSOpenPanel sheet via sheet-focused Go to Folder (cmd+shift+g) and confirmation button press, avoiding fragile Finder column scrolling.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "path": ["type": "string", "description": "Absolute or ~-prefixed path to an existing non-sensitive local file."],
                        "confirm_open": ["type": "boolean", "description": "Press the Open/Choose/Upload button once selected (default true)."],
                        "timeout_ms": ["type": "integer", "minimum": 1000, "maximum": 15000, "description": "Max milliseconds to wait for sheet confirmation (default 6000)."]
                    ],
                    "required": ["path"]
                ]
            ],
            [
                "name": "cu_release",
                "description": "End the active session, disarm the watchdog, clear cached transforms, and delete session capture files.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "reason": ["type": "string"]
                    ]
                ]
            ]
        ]
    }

    /// Process one raw JSON-RPC line and return an optional JSON response string (nil for notifications).
    public func handleJSONLine(_ line: String) async -> String? {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard let data = trimmed.data(using: .utf8),
              let req = JSONCodec.parseObject(data) else {
            return makeErrorResponse(id: NSNull(), code: -32700, message: "Parse error: invalid JSON")
        }

        let id = req["id"]
        guard let method = req["method"] as? String else {
            guard let id else { return nil }
            return makeErrorResponse(id: id, code: -32600, message: "Invalid Request: missing method")
        }

        // JSON-RPC notifications have no `id`
        guard let id else {
            return nil
        }

        let params = (req["params"] as? [String: Any]) ?? [:]

        switch method {
        case "initialize":
            let requestedVersion = params["protocolVersion"] as? String
            let negotiated = requestedVersion ?? MCPServer.protocolVersion
            let result: [String: Any] = [
                "protocolVersion": negotiated,
                "capabilities": [
                    "tools": ["listChanged": false]
                ],
                "serverInfo": [
                    "name": MCPServer.serverName,
                    "version": MCPServer.serverVersion
                ]
            ]
            return makeSuccessResponse(id: id, result: result)

        case "ping":
            return makeSuccessResponse(id: id, result: [:] as [String: Any])

        case "tools/list":
            return makeSuccessResponse(id: id, result: ["tools": MCPServer.toolDefinitions])

        case "tools/call":
            guard let toolName = params["name"] as? String else {
                return makeErrorResponse(id: id, code: -32602, message: "Missing tool name in tools/call")
            }
            let toolArgs = (params["arguments"] as? [String: Any]) ?? [:]
            let res = await session.callTool(name: toolName, args: toolArgs)

            var content: [[String: Any]] = [
                [
                    "type": "text",
                    "text": JSONCodec.stringify(res.payload, pretty: false)
                ]
            ]
            if let b64 = res.imageBase64, let mime = res.imageMimeType {
                content.append([
                    "type": "image",
                    "data": b64,
                    "mimeType": mime
                ])
            }
            return makeSuccessResponse(id: id, result: [
                "content": content,
                "isError": res.isError
            ])

        default:
            return makeErrorResponse(id: id, code: -32601, message: "Method not found: \(method)")
        }
    }

    private func makeSuccessResponse(id: Any, result: Any) -> String {
        JSONCodec.stringify([
            "jsonrpc": "2.0",
            "id": id,
            "result": result
        ])
    }

    private func makeErrorResponse(id: Any, code: Int, message: String) -> String {
        JSONCodec.stringify([
            "jsonrpc": "2.0",
            "id": id,
            "error": [
                "code": code,
                "message": message
            ]
        ])
    }
}
