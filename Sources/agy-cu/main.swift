import AgyCUCore
import Darwin
import Foundation

private func writeStderr(_ message: String) {
    if let data = (message + "\n").data(using: .utf8) {
        FileHandle.standardError.write(data)
    }
}

private func writeStdoutLine(_ line: String) {
    if let data = (line + "\n").data(using: .utf8) {
        FileHandle.standardOutput.write(data)
        fflush(stdout)
    }
}

@main
struct AgyCUEntrypoint {
    static func main() async {
        let args = CommandLine.arguments
        let session = CUSession()
        defer { session.shutdownCleanup() }

        signal(SIGTERM, SIG_IGN)
        signal(SIGINT, SIG_IGN)
        let sigTermSrc = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .global(qos: .utility))
        sigTermSrc.setEventHandler {
            session.shutdownCleanup()
            exit(0)
        }
        sigTermSrc.resume()
        let sigIntSrc = DispatchSource.makeSignalSource(signal: SIGINT, queue: .global(qos: .utility))
        sigIntSrc.setEventHandler {
            session.shutdownCleanup()
            exit(0)
        }
        sigIntSrc.resume()

        if args.count >= 2 && args[1] == "--cli" {
            let sub = args.count >= 3 ? args[2] : "status"
            switch sub {
            case "status":
                let res = await session.callTool(name: "cu_status", args: [:])
                writeStdoutLine(JSONCodec.stringify(res.payload, pretty: true))
                exit(res.isError ? 1 : 0)
            case "apps":
                let res = await session.callTool(name: "cu_apps", args: ["action": "list"])
                writeStdoutLine(JSONCodec.stringify(res.payload, pretty: true))
                exit(res.isError ? 1 : 0)
            default:
                writeStderr("Usage: agy-cu [--cli status | --cli apps]")
                exit(2)
            }
        }

        let server = MCPServer(session: session)
        while let line = readLine(strippingNewline: true) {
            if let response = await server.handleJSONLine(line) {
                writeStdoutLine(response)
            }
        }
    }
}
