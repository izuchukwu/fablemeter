import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

enum FleetUnknownReason: String, Error {
    case noTokenFile
    case noMatch
    case ambiguous
    case unmappedName
    case unreachable
}

enum FleetResult: Equatable {
    case resolved(UUID)
    case unknown(reason: FleetUnknownReason)
}

enum FleetActive {
    struct Probe: Decodable, Equatable {
        let present: Bool
        let matches: [String]
    }

    static let outputLimit = 4 * 1024

    // The only credential-dependent data that crosses SSH is the matching names.
    // Read the files as data rather than sourcing them as shell commands.
    static let probeScript = #"""
    import hashlib
    import hmac
    import json
    import os
    from pathlib import Path
    import re

    def digest(path):
        with path.open("rb") as stream:
            for line in stream:
                key, sep, value = line.partition(b"=")
                if sep and key.strip() == b"CLAUDE_CODE_OAUTH_TOKEN":
                    value = value.strip()
                    while len(value) >= 2 and value[:1] in (b"'", b'"') and value[-1:] == value[:1]:
                        value = value[1:-1].strip()
                    if value:
                        return hashlib.sha256(value).digest()
                    break
        raise ValueError

    def probe():
        root = Path(os.environ.get("FLEET_SECRETS_DIR", "~/.claude/secrets")).expanduser()
        try:
            active = digest(root / "claude-fleet-oauth-token.env")
        except FileNotFoundError:
            return {"present": False, "matches": []}

        matches = set()
        for path in root.iterdir():
            match = re.fullmatch(
                r"claude-fleet-oauth-token(?:\.env\.(?!bak)([a-z][a-z0-9]*)|-([a-z][a-z0-9]*)\.env)",
                path.name,
            )
            if match and hmac.compare_digest(active, digest(path)):
                matches.add(match[1] or match[2])
        return {"present": True, "matches": sorted(matches)}

    try:
        print(json.dumps(probe(), separators=(",", ":")))
    except OSError:
        print('{"present":false,"error":"read"}')
    except (ValueError, RuntimeError):
        print('{"present":false,"error":"format"}')
    """# + "\n"

    static func parse(_ data: Data) -> Probe? {
        guard data.count <= outputLimit,
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              Set(object.keys) == ["present", "matches"],
              let probe = try? JSONDecoder().decode(Probe.self, from: data),
              probe.present || probe.matches.isEmpty,
              probe.matches.allSatisfy({ $0.range(of: #"\A[a-z][a-z0-9]*\z"#, options: .regularExpression) != nil })
        else { return nil }
        return probe
    }

    static func resolve(_ probe: Probe?, accounts: [Account]) -> FleetResult {
        switch resolveRow(probe, rows: accounts.map { ($0.nickname, $0.label) }) {
        case .success(let index): return .resolved(accounts[index].id)
        case .failure(let reason): return .unknown(reason: reason)
        }
    }

    // Index-based so older follower snapshots with label-based row IDs can
    // still identify one row without inventing an account UUID.
    static func resolveRow(_ probe: Probe?, rows: [(nickname: String, label: String)]) -> Result<Int, FleetUnknownReason> {
        guard let probe else { return .failure(.unreachable) }
        guard probe.present else { return .failure(.noTokenFile) }
        let names = Set(probe.matches)
        guard !names.isEmpty else { return .failure(.noMatch) }
        guard names.count == 1, let name = names.first else { return .failure(.ambiguous) }
        let nicknameHits = rows.indices.filter { rows[$0].nickname.lowercased() == name }
        let hits = nicknameHits.isEmpty ? rows.indices.filter { rows[$0].label.lowercased() == name } : nicknameHits
        guard hits.count <= 1 else { return .failure(.ambiguous) }
        guard let first = hits.first else { return .failure(.unmappedName) }
        return .success(first)
    }
}

final class FleetProbe: @unchecked Sendable {
    private static let maxAge: TimeInterval = 20 * 60
    private static let interval: TimeInterval = 60
    private let host: String
    private struct Cache {
        var attempted = Date.distantPast
        var completed = Date.distantPast
        var probe: FleetActive.Probe?
        var running = false
    }
    private let cache = Locked(initialState: Cache())

    init(environment: [String: String] = ProcessInfo.processInfo.environment) {
        host = environment["FABLEMETER_FLEET_HOST"] ?? "icon-remote"
    }

    func result(now: Date = Date()) -> FleetActive.Probe? {
        cache.withLock {
            let age = now.timeIntervalSince($0.completed)
            return age >= 0 && age <= Self.maxAge ? $0.probe : nil
        }
    }

    func refreshIfDue(onUpdate: @escaping @Sendable () -> Void = {}) {
        guard !host.isEmpty, !host.hasPrefix("-"),
              host.rangeOfCharacter(from: .whitespacesAndNewlines) == nil
        else { return }
        let now = Date()
        let started = cache.withLock {
            let sinceAttempt = now.timeIntervalSince($0.attempted)
            guard !$0.running, sinceAttempt < 0 || sinceAttempt >= Self.interval else { return false }
            $0.running = true
            $0.attempted = now
            return true
        }
        guard started else { return }
        DispatchQueue.global(qos: .utility).async { [self] in
            let probe = Self.run(
                executable: URL(fileURLWithPath: "/usr/bin/ssh"),
                arguments: [
                    "-o", "BatchMode=yes", "-o", "ConnectTimeout=5", "-o", "ServerAliveInterval=3",
                    host, "python3", "-"
                ]
            )
            cache.withLock {
                $0.running = false
                $0.completed = Date()
                $0.probe = probe
            }
            onUpdate()
        }
    }

    /// Blocking runner for the utility queue or the selftest. O_NONBLOCK keeps
    /// stdout inside the deadline even if a descendant holds the pipe open.
    static func run(
        executable: URL, arguments: [String], environment: [String: String]? = nil,
        timeout: TimeInterval = 10, log: (String) -> Void = { Log.role.notice($0) }
    ) -> FleetActive.Probe? {
        let deadline = DispatchTime.now() + timeout
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.environment = environment
        let input = Pipe()
        let output = Pipe()
        process.standardInput = input.fileHandleForReading
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        let fd = output.fileHandleForReading.fileDescriptor
        guard fcntl(fd, F_SETFL, O_NONBLOCK) != -1 else {
            log("fleet probe: pipe failed")
            return nil
        }
        do {
            // The script fits in the pipe buffer, and its read end is open.
            // Filling it before launch avoids SIGPIPE if the child exits early.
            try input.fileHandleForWriting.write(contentsOf: Data(FleetActive.probeScript.utf8))
            try input.fileHandleForWriting.close()
            try process.run()
        } catch {
            log("fleet probe: launch failed")
            return nil
        }
        try? input.fileHandleForReading.close()

        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 1024)
        var eof = false
        while DispatchTime.now() < deadline {
            if !eof {
                // Read at most one byte past the limit to detect excess output.
                let limit = min(buffer.count, FleetActive.outputLimit - data.count + 1)
                let count = buffer.withUnsafeMutableBytes { read(fd, $0.baseAddress, limit) }
                if count > 0 {
                    guard data.count + count <= FleetActive.outputLimit else {
                        if process.isRunning { _ = kill(process.processIdentifier, SIGKILL) }
                        log("fleet probe: oversized output")
                        return nil
                    }
                    data.append(contentsOf: buffer.prefix(count))
                    continue
                }
                if count == 0 { eof = true }
                else if errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR {
                    if process.isRunning { _ = kill(process.processIdentifier, SIGKILL) }
                    log("fleet probe: read failed")
                    return nil
                }
            }
            if eof && !process.isRunning {
                guard process.terminationStatus == 0, let probe = FleetActive.parse(data) else {
                    log("fleet probe: no valid result")
                    return nil
                }
                log("fleet probe: completed")
                return probe
            }
            Thread.sleep(forTimeInterval: 0.01)
        }
        if process.isRunning { _ = kill(process.processIdentifier, SIGKILL) }
        log("fleet probe: timeout")
        return nil
    }
}
