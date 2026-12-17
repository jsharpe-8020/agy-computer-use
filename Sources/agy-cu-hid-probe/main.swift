import AppKit
import Carbon.HIToolbox
import CoreGraphics
import Foundation

private func currentCursorGlobal() -> CGPoint {
    if let loc = CGEvent(source: nil)?.location {
        return loc
    }
    return CGPoint(x: 500, y: 500)
}

let args = CommandLine.arguments
guard args.count >= 2 else {
    fputs("Usage: agy-cu-hid-probe --mouse-jump <dx> <dy> | --double-esc\n", stderr)
    exit(2)
}

let source = CGEventSource(stateID: .hidSystemState)

switch args[1] {
case "--mouse-jump":
    let dx = args.count >= 3 ? (Double(args[2]) ?? 120) : 120
    let dy = args.count >= 4 ? (Double(args[3]) ?? 0) : 0
    let cur = currentCursorGlobal()
    let bounds = CGDisplayBounds(CGMainDisplayID())
    var nx = cur.x + dx
    if nx > Double(bounds.maxX) - 60 || nx < Double(bounds.minX) + 60 {
        nx = cur.x - dx
    }
    var ny = cur.y + dy
    if ny > Double(bounds.maxY) - 60 || ny < Double(bounds.minY) + 60 {
        ny = cur.y - dy
    }
    let target = CGPoint(x: nx, y: ny)
    CGWarpMouseCursorPosition(target)
    guard let ev = CGEvent(mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: target, mouseButton: .left) else {
        exit(1)
    }
    ev.setIntegerValueField(.eventSourceUserData, value: 0)
    ev.post(tap: .cghidEventTap)
    print("{\"ok\":true,\"event\":\"mouse_jump\",\"x\":\(target.x),\"y\":\(target.y)}")

case "--double-esc":
    for i in 0..<2 {
        guard let down = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_Escape), keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_Escape), keyDown: false) else {
            exit(1)
        }
        down.setIntegerValueField(.eventSourceUserData, value: 0)
        up.setIntegerValueField(.eventSourceUserData, value: 0)
        down.post(tap: .cghidEventTap)
        usleep(4_000)
        up.post(tap: .cghidEventTap)
        if i == 0 { usleep(45_000) }
    }
    print("{\"ok\":true,\"event\":\"double_esc\"}")

default:
    fputs("Unknown flag \(args[1])\n", stderr)
    exit(2)
}
