import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// The core's own pure checks, run by the menu bar app's `--selftest` and by
/// `fablemeter-server selftest` alike, so the server's logic is proven on the
/// machine it runs on and not only on the Mac that built it. The network check
/// uses loopback, and the fleet check uses Python and temporary files.
enum CoreChecks {
    typealias Check = (_ name: String, _ ok: Bool, _ detail: String) -> Void

    static func run(_ check: Check) {
        historyChecks(check)
        oob(check)
        roles(check)
        replay(check)
        followerState(check)
        fleetActive(check)
        followerFleetState(check)
        startup(check)
        wire(check)
        slackConfig(check)
        followerDrawing(check)
        serverMenu(check)
        promoteSequence(check)
        keepOwnSignIn(check)
        signInIdentity(check)
        numberShapes(check)
        snapshotSource(check)
        machineIds(check)
        savedLogins(check)
        HTTPSeamCheck.run(check)
    }

    static func historyChecks(_ check: Check) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("history.json")
        let now = Date(timeIntervalSince1970: 2_000_000)
        let a = UUID(), b = UUID()
        var history = UsageHistory(file: file, now: now)
        do {
            try history.record(UsageSample(accountID: a, date: now.addingTimeInterval(-6 * 3600), percent: 25), now: now)
            try history.record(UsageSample(accountID: a, date: now.addingTimeInterval(-3600), percent: 40), now: now)
            try history.record(UsageSample(accountID: b, date: now, percent: 50), now: now)
            let loaded = UsageHistory(file: file, now: now)
            check("history: persists and isolates accounts", loaded.samples.count == 3 && loaded.slice(accountID: b, window: .week, now: now).count == 1, "")
            check("history: slices windows", loaded.slice(accountID: a, window: .fiveHours, now: now).count == 1 && loaded.slice(accountID: a, window: .day, now: now).count == 2, "")
            let later = now.addingTimeInterval(7 * 24 * 3600 + 1)
            var pruned = UsageHistory(file: file, now: later)
            try pruned.record(UsageSample(accountID: a, date: later, percent: 0), now: later)
            check("history: prunes and persists retention", UsageHistory(file: file, now: later).samples.count == 1, "")
            let moved = dir.appendingPathComponent("new/history.json")
            var migrated = UsageHistory(file: moved, legacy: file, now: later)
            check("history: an old file is read when the new one does not exist yet", migrated.samples.count == 1, "")
            try migrated.record(UsageSample(accountID: b, date: later, percent: 5), now: later)
            check("history: the next save lands at the new path", UsageHistory(file: moved, now: later).samples.count == 2, "")
            check("history: once the new file exists the old one is ignored", UsageHistory(file: moved, legacy: file, now: later).samples.count == 2, "")
        } catch {
            check("history: persistence", false, "\(error)")
        }
    }

    // MARK: Machine id spelling
    //
    // Foundation mints ids in uppercase; the web stores them lowercased. Every
    // comparison between this machine's id and one the web returned must agree
    // across that difference, and no spelling may ever turn "someone else is
    // the server" into "I am".

    static func machineIds(_ check: Check) {
        let upper = "AAAAAAAA-1111-2222-3333-444444444444"
        let lower = upper.lowercased()
        let otherLower = "bbbbbbbb-1111-2222-3333-444444444444"
        func remote(_ json: [String: Any]) -> RemoteState? {
            RemoteState.decode(try! JSONSerialization.data(withJSONObject: json))
        }

        check("machine id: normalize lowercases and trims", MachineID.normalize(" \(upper)\n") == lower, "")
        check("machine id: same() ignores case", MachineID.same(upper, lower), "")
        check("machine name: FABLEMETER_MACHINE_NAME overrides the hostname, trimmed",
              MachineIdentity.displayName(environment: ["FABLEMETER_MACHINE_NAME": "  Icon Remote\n"], fallback: "1kxdd40caw") == "Icon Remote", "")
        check("machine name: a blank override falls back to the hostname",
              MachineIdentity.displayName(environment: ["FABLEMETER_MACHINE_NAME": " \n"], fallback: "1kxdd40caw") == "1kxdd40caw", "")
        check("machine name: no override is the hostname",
              MachineIdentity.displayName(environment: [:], fallback: "1kxdd40caw") == "1kxdd40caw", "")
        check("machine id: same() never matches a missing id",
              !MachineID.same(nil, lower) && !MachineID.same(lower, nil) && !MachineID.same(nil, nil), "")
        check("machine id: same() never matches two empty ids", !MachineID.same("", " "), "")

        let decoded = remote([
            "server": ["machineId": upper, "machine": "mac"],
            "machines": [["machineId": upper, "machine": "mac", "role": "server"]],
        ])!
        check("machine id: decoding a web answer normalizes server and machine ids",
              decoded.server?.machineId == lower && decoded.machines.first?.machineId == lower, "")

        let meServerNoYou = remote(["server": ["machineId": lower, "machine": "mac"], "machines": []])!
        check("machine id: uppercase local id matches the web's lowercase server (no 'you')",
              meServerNoYou.election(machineId: upper) == .thisMachine, "")
        let otherServerNoYou = remote(["server": ["machineId": otherLower, "machine": "fly"], "machines": []])!
        check("machine id: mixed case never makes this machine the server",
              otherServerNoYou.election(machineId: "aAaAaAaA-1111-2222-3333-444444444444") != .thisMachine
                && !RoleDecision.shouldPoll(remote: otherServerNoYou, machineId: upper, lastDecision: true), "")
        let followerSaysWeb = remote(["server": ["machineId": lower, "machine": "mac"],
                                      "you": ["role": "follower"], "machines": []])!
        check("machine id: the web's 'you' still outranks any local id comparison",
              followerSaysWeb.election(machineId: upper) != .thisMachine, "")

        let menuState = remote([
            "server": ["machineId": otherLower, "machine": "fly"], "you": ["role": "follower"],
            "machines": [["machineId": otherLower, "machine": "fly", "role": "server"],
                         ["machineId": lower, "machine": "mac", "role": "follower"]],
        ])!
        let rows = ServerMenuModel.machineRows(remote: menuState, machineId: upper)
        check("machine id: the submenu marks This Mac across the case difference",
              rows.contains(.machine(title: "mac (This Mac)", isServer: false))
                && rows.contains(.machine(title: "fly", isServer: true)), "\(rows)")
        check("machine id: This Mac is marked exactly once",
              rows.filter { if case .machine(let t, _) = $0 { return t.hasSuffix("(This Mac)") }; return false }.count == 1, "")

        check("machine id: a snapshot is the server's across the case difference",
              SnapshotSource.isServers(snapshot: ["machineId": upper],
                                       server: ServerInfo(machineId: lower, machine: "mac", since: nil),
                                       webSaysStale: false), "")
        check("machine id: WebClient sends the normalized spelling",
              WebClient(key: "k", machineId: upper, machine: "mac").machineId == lower, "")

        // The stored id: an older build wrote uppercase. Reading it must give
        // the same machine, in the one spelling, without rewriting the file.
        let saved = MachineIdentity.directoryOverride
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("fablemeter-machineid-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        MachineIdentity.directoryOverride = dir
        // Restored on every exit from here, so no later edit can leave the
        // real machine-id reachable to a write meant for the temp directory.
        defer {
            MachineIdentity.directoryOverride = saved
            try? FileManager.default.removeItem(at: dir)
        }
        let file = dir.appendingPathComponent("machine-id")
        try? (upper + "\n").write(to: file, atomically: true, encoding: .utf8)
        let read = MachineIdentity.id()
        let onDisk = try? String(contentsOf: file, encoding: .utf8)
        check("machine id: an uppercase stored id reads back lowercase", read == lower, "got \(read)")
        check("machine id: reading never rewrites the stored id", onDisk == upper + "\n", "")
        try? FileManager.default.removeItem(at: file)
        let minted = MachineIdentity.id()
        check("machine id: a fresh id is minted lowercase", minted == minted.lowercased() && UUID(uuidString: minted) != nil, "")
    }

    // MARK: Paste-back sign-in

    static func oob(_ check: Check) {
        let state = "STATE123"
        func parse(_ s: String) -> Result<String, Error> { Result { try OOB.parse(s, expectedState: state) } }

        check("oob: code#state with the right state parses to the code",
              (try? parse("abc123#STATE123").get()) == "abc123", "")
        check("oob: a bare code parses (state absent is accepted — the verifier still guards it)",
              (try? parse("abc123").get()) == "abc123", "")
        check("oob: surrounding whitespace and a trailing newline are ignored",
              (try? parse("  abc123#STATE123 \n").get()) == "abc123", "")
        check("oob: a pasted callback URL yields its code",
              (try? parse("https://platform.claude.com/oauth/code/callback?code=abc123&state=STATE123").get()) == "abc123", "")
        if case .failure(let e) = parse("abc123#OTHER") {
            check("oob: a code for another attempt is refused", (e as? OOB.PasteError) == .stateMismatch, "")
        } else { check("oob: a code for another attempt is refused", false, "parsed") }
        if case .failure(let e) = parse("   ") {
            check("oob: an empty paste is refused", (e as? OOB.PasteError) == .empty, "")
        } else { check("oob: an empty paste is refused", false, "parsed") }
        if case .failure(let e) = parse("#STATE123") {
            check("oob: a state with no code is refused", (e as? OOB.PasteError) == .empty, "")
        } else { check("oob: a state with no code is refused", false, "parsed") }
        if case .failure(let e) = parse("https://platform.claude.com/oauth/code/callback?error=access_denied&error_description=nope") {
            check("oob: a denial URL surfaces as denied, not as a code", (e as? OOB.PasteError) == .denied("nope"), "")
        } else { check("oob: a denial URL surfaces as denied, not as a code", false, "parsed") }

        let url = OOB.authorizeURL(challenge: "CH", state: "ST")
        let items = Dictionary(uniqueKeysWithValues: (URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        check("oob: redirect is Claude Code's MANUAL_REDIRECT_URL",
              items["redirect_uri"] == "https://platform.claude.com/oauth/code/callback", items["redirect_uri"] ?? "nil")
        check("oob: same authorize host as the browser flow",
              url.absoluteString.hasPrefix(Constants.authorizeURL + "?"), url.host ?? "nil")
        check("oob: PKCE S256 with our challenge and state",
              items["code_challenge"] == "CH" && items["code_challenge_method"] == "S256" && items["state"] == "ST", "")
        check("oob: client id, code=true, response_type=code, read-only scope",
              items["client_id"] == Constants.clientID && items["code"] == "true"
              && items["response_type"] == "code" && items["scope"] == Constants.scope, "")
        let a = OOB.begin(), b = OOB.begin()
        check("oob: every attempt has its own verifier and state", a.verifier != b.verifier && a.state != b.state, "")
        check("oob: the URL carries the challenge, never the verifier",
              !a.url.absoluteString.contains(a.verifier) && a.url.absoluteString.contains(PKCE.challenge(for: a.verifier)), "")
    }

    // MARK: Roles

    static func roles(_ check: Check) {
        let me = "ME", other = "OTHER"
        func remote(_ json: [String: Any]) -> RemoteState? {
            RemoteState.decode(try! JSONSerialization.data(withJSONObject: json))
        }
        let unelected = remote([
            "snapshot": NSNull(), "server": NSNull(), "you": ["role": "server"],
            "machines": [["machineId": me, "machine": "mac", "role": "server"],
                         ["machineId": other, "machine": "fly", "role": "server"]],
        ])!
        check("role: unelected is its own state, not 'server'", unelected.election(machineId: me) == .unelected, "")
        check("role: unelected drops the web's everyone-is-server roles", unelected.machines.allSatisfy { $0.role == nil } && unelected.you == nil, "")
        check("role: unelected keeps polling (upgrade changes nothing)",
              RoleDecision.shouldPoll(remote: unelected, machineId: me, lastDecision: false), "")

        let meServer = remote(["server": ["machineId": me, "machine": "mac"], "you": ["role": "server"], "machines": []])!
        let otherServer = remote(["server": ["machineId": other, "machine": "fly"], "you": ["role": "follower"], "machines": []])!
        let otherNoYou = remote(["server": ["machineId": other, "machine": "fly"], "machines": []])!
        let meNoYou = remote(["server": ["machineId": me, "machine": "mac"], "machines": []])!
        check("role: the web naming this machine means poll", RoleDecision.shouldPoll(remote: meServer, machineId: me, lastDecision: false), "")
        check("role: another server means never poll", !RoleDecision.shouldPoll(remote: otherServer, machineId: me, lastDecision: true), "")
        check("role: without 'you', the server id decides (other)", !RoleDecision.shouldPoll(remote: otherNoYou, machineId: me, lastDecision: true), "")
        check("role: without 'you', the server id decides (this)", RoleDecision.shouldPoll(remote: meNoYou, machineId: me, lastDecision: false), "")
        check("role: an unreachable web keeps a server polling", RoleDecision.shouldPoll(remote: nil, machineId: me, lastDecision: true), "")
        check("role: an unreachable web never promotes a follower", !RoleDecision.shouldPoll(remote: nil, machineId: me, lastDecision: false), "")

        check("role: a 409 demotes at once, even with the web unreachable",
              !Engine.nextIsServer(current: true, demoted: true, remote: nil, machineId: me), "")
        check("role: after a 409, another server keeps it a follower",
              !Engine.nextIsServer(current: true, demoted: true, remote: otherServer, machineId: me), "")
        check("role: only the web naming this machine again re-promotes it",
              Engine.nextIsServer(current: false, demoted: false, remote: meServer, machineId: me), "")

        func status(_ code: Int) -> WebError? {
            let r = HTTPURLResponse(url: URL(string: "https://x")!, statusCode: code, httpVersion: nil, headerFields: nil)!
            do { try WebClient.check(r); return nil } catch { return error as? WebError }
        }
        check("role: 409 from the web reads as not-server", status(409) == .notServer, "")
        check("role: 401 reads as key rejected", status(401) == .keyRejected, "")
        check("role: 200 is fine", status(200) == nil, "")
        check("role: garbage from /api/state is refused, not guessed", RemoteState.decode(Data("nope".utf8)) == nil, "")
    }

    // MARK: Warning replay

    static func replay(_ check: Check) {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let fresh = ServerWarning(key: "k1", title: "P: 5-hour at 92%", body: "Resets", firedAt: now.addingTimeInterval(-10 * 60))
        let old = ServerWarning(key: "k2", title: "C: weekly at 95%", body: "Resets", firedAt: now.addingTimeInterval(-3 * 3600))
        let edge = ServerWarning(key: "k3", title: "I: fast burn", body: "x", firedAt: now.addingTimeInterval(-30 * 60))
        let future = ServerWarning(key: "k4", title: "skew", body: "x", firedAt: now.addingTimeInterval(3600))
        let first = WarningReplay.decide([fresh, old, edge, future], shown: [], now: now)
        check("replay: a warning fired 10 minutes ago is shown", first.show.contains(fresh), "")
        check("replay: exactly 30 minutes old is still shown", first.show.contains(edge), "")
        check("replay: a 3-hour-old crossing is NOT replayed on wake", !first.show.contains(old), "")
        check("replay: a far-future stamp (clock skew) is not shown", !first.show.contains(future), "")
        check("replay: skipped ones are marked seen so they never come back", first.markSeen.isSuperset(of: ["k1", "k2", "k3", "k4"]), "")
        let second = WarningReplay.decide([fresh, old, edge], shown: first.markSeen, now: now)
        check("replay: each key is shown once", second.show.isEmpty, "\(second.show.count) re-shown")

        let ledger = WarningLedger()
        let w = UsageWarning(title: "t", body: "b", key: "dup")
        ledger.record([w], at: now)
        ledger.record([w], at: now.addingTimeInterval(60))
        check("ledger: a key is recorded once, with its first firing time",
              ledger.recent(now: now).count == 1 && ledger.recent(now: now).first?.firedAt == now, "")
        check("ledger: nothing older than a day travels", ledger.recent(now: now.addingTimeInterval(25 * 3600)).isEmpty, "")
        let round = ServerWarning.decode([fresh.json])
        check("ledger: warnings round-trip through the wire", round == [fresh], "\(round)")
    }

    // MARK: Fleet active account

    static func fleetActive(_ check: Check) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("fablemeter-fleet-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let iconicToken = "obviously-fake-fleet-token"
        let otherToken = "obviously-fake-unmatched-token"
        let forbidden = [
            iconicToken, otherToken,
            "6f4b14c32b39c915a58ab774f39205f15ea597e15c337c03fb4e27dac0d8ed5f",
            "bd33d471595056f67d11a7db2d851ea42c83606a160379f908d7603ef9bcffc8",
        ]
        let iconic = Account(email: "iconic@example.test", nickname: "Iconic", label: "I", refreshToken: iconicToken)
        let charm = Account(email: "charm@example.test", nickname: "Charm", label: "C", refreshToken: otherToken)
        let accounts = [iconic, charm]
        let script = dir.appendingPathComponent("probe.py")
        let env = URL(fileURLWithPath: "/usr/bin/env")
        var environment = ProcessInfo.processInfo.environment
        environment["FLEET_SECRETS_DIR"] = dir.path
        let log = Locked<[String]>(initialState: [])

        func excludesSecrets(_ value: String) -> Bool {
            forbidden.allSatisfy { !value.contains($0) }
        }

        func tokenFile(_ name: String, _ token: String) throws {
            try "CLAUDE_CODE_OAUTH_TOKEN=\(token)\n".write(
                to: dir.appendingPathComponent(name), atomically: true, encoding: .utf8
            )
        }

        func probe() throws -> FleetActive.Probe? {
            let process = Process()
            let output = Pipe()
            process.executableURL = env
            process.arguments = ["python3", script.path]
            process.environment = environment
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice
            try process.run()
            let data = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            let stdout = String(decoding: data, as: UTF8.self)
            check("fleet probe: stdout is one line with no fixture token or digest",
                  process.terminationStatus == 0 && stdout.split(separator: "\n").count == 1
                  && excludesSecrets(stdout), "")
            return FleetActive.parse(data)
        }

        func body(_ fleet: FleetResult, mac: UUID?) -> [String: Any] {
            LocalState.body(accounts: accounts, states: [:], fableFirst: true, activeID: mac, fleet: fleet)
        }

        func marked(_ key: String, in body: [String: Any]) -> [String] {
            ((body["accounts"] as? [[String: Any]]) ?? []).filter { ($0[key] as? Bool) == true }
                .compactMap { $0["nickname"] as? String }
        }

        func verifyUnknown(_ result: FleetResult, _ reason: FleetUnknownReason) {
            let state = body(result, mac: iconic.id)
            check("fleet state: \(reason.rawValue) has no fleet marker and retains the Mac identity",
                  result == .unknown(reason: reason) && (state["fleetResolved"] as? Bool) == false
                  && (state["fleetUnknownReason"] as? String) == reason.rawValue
                  && (state["fleetMismatch"] as? Bool) == false && marked("isFleetActive", in: state).isEmpty
                  && (state["activeResolved"] as? Bool) == true
                  && marked("isMacLogin", in: state) == ["Iconic"] && marked("isActive", in: state) == ["Iconic"], "")
        }

        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try FleetActive.probeScript.write(to: script, atomically: true, encoding: .utf8)
            try tokenFile("claude-fleet-oauth-token.env.iconic", iconicToken)
            try tokenFile("claude-fleet-oauth-token-iconic.env", iconicToken)
            try tokenFile("claude-fleet-oauth-token.env.bak123", iconicToken)
            try tokenFile("claude-fleet-oauth-token.env.charm-wrong", iconicToken)
            try tokenFile("claude-fleet-oauth-token-charm-wrong.env", iconicToken)
            verifyUnknown(FleetActive.resolve(try probe(), accounts: accounts), .noTokenFile)

            try tokenFile("claude-fleet-oauth-token.env", otherToken)
            verifyUnknown(FleetActive.resolve(try probe(), accounts: accounts), .noMatch)

            try tokenFile("claude-fleet-oauth-token.env", "  '\(iconicToken)'  ")
            let matched = try probe()
            let result = FleetActive.resolve(matched, accounts: accounts)
            check("fleet probe: matching hashes across both copy styles produce one name",
                  matched?.matches == ["iconic"] && result == .resolved(iconic.id), "")
            verifyUnknown(FleetActive.resolve(matched, accounts: [charm]), .unmappedName)

            let shortName = FleetActive.Probe(present: true, matches: ["i"])
            let nicknamePriority = Account(email: "other@example.test", nickname: "I", label: "O", refreshToken: "-")
            check("fleet mapping: case-insensitive nicknames take priority over labels",
                  FleetActive.resolve(shortName, accounts: [iconic, nicknamePriority]) == .resolved(nicknamePriority.id), "")
            check("fleet mapping: case-insensitive labels are the fallback",
                  FleetActive.resolve(shortName, accounts: accounts) == .resolved(iconic.id), "")
            let duplicate = Account(email: "duplicate@example.test", nickname: "ICONIC", label: "O", refreshToken: "-")
            if case .unknown = FleetActive.resolve(matched, accounts: [iconic, duplicate]) {
                check("fleet mapping: a duplicate nickname is unknown", true, "")
            } else {
                check("fleet mapping: a duplicate nickname is unknown", false, "")
            }

            let agree = body(result, mac: iconic.id)
            check("fleet state: agreement marks one row and clears mismatch",
                  (agree["fleetResolved"] as? Bool) == true && agree["fleetUnknownReason"] == nil
                  && (agree["fleetMismatch"] as? Bool) == false
                  && marked("isFleetActive", in: agree) == ["Iconic"] && marked("isMacLogin", in: agree) == ["Iconic"], "")
            let disagree = body(result, mac: charm.id)
            check("fleet state: mismatch marks each account and keeps the guard on the Mac login",
                  (disagree["fleetMismatch"] as? Bool) == true && (disagree["activeResolved"] as? Bool) == true
                  && marked("isFleetActive", in: disagree) == ["Iconic"] && marked("isMacLogin", in: disagree) == ["Charm"]
                  && marked("isActive", in: disagree) == ["Charm"], "")
            let noMac = body(result, mac: nil)
            check("fleet state: the fleet can resolve without a Mac login",
                  (noMac["fleetMismatch"] as? Bool) == false && marked("isFleetActive", in: noMac) == ["Iconic"]
                  && marked("isMacLogin", in: noMac).isEmpty, "")
            let encoded = String(decoding: try JSONSerialization.data(withJSONObject: disagree), as: UTF8.self)
            check("fleet state: fixture tokens, digests, and email addresses stay out of JSON",
                  excludesSecrets(encoded) && !encoded.contains("@"), "")

            let throughRunner = FleetProbe.run(
                executable: env, arguments: ["python3", "-"], environment: environment,
                log: { message in log.withLock { $0.append(message) } }
            )
            check("fleet probe: the process runner feeds the real script on stdin",
                  FleetActive.resolve(throughRunner, accounts: accounts) == .resolved(iconic.id), "")

            try tokenFile("claude-fleet-oauth-token-charm.env", iconicToken)
            let ambiguous = try probe()
            check("fleet probe: two distinct matching names are sorted", ambiguous?.matches == ["charm", "iconic"], "")
            verifyUnknown(FleetActive.resolve(ambiguous, accounts: accounts), .ambiguous)

            try tokenFile("claude-fleet-oauth-token.env", "\"\"")
            let malformed = try probe()
            check("fleet probe: a malformed live file produces an error result", malformed == nil, "")
        } catch {
            check("fleet probe: run in a temporary directory", false, "")
        }

        let valid = Data(#"{"present":true,"matches":["iconic"]}"#.utf8)
        let atLimit = valid + Data(repeating: 32, count: 4096 - valid.count)
        let oversize = atLimit + Data([32])
        check("fleet parse: refuse garbage and output beyond 4 KB",
              FleetActive.parse(Data("garbage".utf8)) == nil
              && FleetActive.parse(atLimit) != nil && FleetActive.parse(oversize) == nil, "")

        let start = ProcessInfo.processInfo.systemUptime
        let timedOut = FleetProbe.run(
            executable: env,
            arguments: [
                "python3", "-c",
                "import signal, sys, time\nsignal.signal(signal.SIGTERM, signal.SIG_IGN)\nprint(sys.argv[1], flush=True)\nprint(sys.argv[2], file=sys.stderr, flush=True)\ntime.sleep(5)",
                iconicToken, forbidden[2],
            ],
            timeout: 0.5,
            log: { message in log.withLock { $0.append(message) } }
        )
        let elapsed = ProcessInfo.processInfo.systemUptime - start
        let statuses = log.withLock { $0 }
        verifyUnknown(FleetActive.resolve(timedOut, accounts: accounts), .unreachable)
        check("fleet probe: hard timeout stops a sleeping command within the bound",
              timedOut == nil && elapsed < 3 && statuses.contains("fleet probe: timeout"), "")
        check("fleet probe: diagnostics omit fixture stdout and stderr",
              !statuses.isEmpty && statuses.allSatisfy(excludesSecrets), "")
    }

    // MARK: Follower state

    static func followerState(_ check: Check) {
        let serverStamp = "2026-09-23T10:00:00Z"
        let personal = "11111111-1111-1111-1111-111111111111"
        let charm = "22222222-2222-2222-2222-222222222222"
        let snapshot: [String: Any] = [
            "updatedAt": serverStamp,
            "machineId": "FLY",
            "warnings": [["key": "k", "title": "t", "body": "b", "firedAt": serverStamp]],
            "accounts": [
                ["id": "1", "label": "P", "nickname": "Personal", "accountId": personal, "headroom": 94.0, "verdict": "Available", "isStale": false,
                 "buckets": ["fiveHour": ["percent": 6.0, "resetsAt": NSNull()], "weekly": ["percent": NSNull(), "resetsAt": NSNull()], "fable": ["percent": 0.0, "resetsAt": NSNull()]]],
                ["id": "2", "label": "C", "nickname": "Charm", "accountId": charm, "headroom": NSNull(), "verdict": "No data", "isStale": true, "buckets": [:]],
            ],
        ]
        let body = LocalState.body(followingServer: snapshot, activeAccountId: personal.uppercased())
        check("follower: updatedAt is the SERVER's, not the copy time", (body["updatedAt"] as? String) == serverStamp, "")
        check("follower: the warnings list stays off the fleet's file", body["warnings"] == nil, "")
        let rows = (body["accounts"] as? [[String: Any]]) ?? []
        check("follower: the active account is marked by account id (case-insensitive)",
              (rows.first?["isActive"] as? Bool) == true && (rows.last?["isActive"] as? Bool) == false, "")
        check("follower: active resolved when exactly one id matched", (body["activeResolved"] as? Bool) == true, "")
        let buckets = rows.first?["buckets"] as? [String: Any]
        check("follower: a null reading stays null", ((buckets?["weekly"] as? [String: Any])?["percent"]) is NSNull, "")
        check("follower: a reported zero stays zero", ((buckets?["fable"] as? [String: Any])?["percent"] as? Double) == 0, "")
        check("follower: null headroom stays null", rows.last?["headroom"] is NSNull, "")
        let none = LocalState.body(followingServer: snapshot, activeAccountId: nil)
        check("follower: no signed-in account id means unresolved, never a guess", (none["activeResolved"] as? Bool) == false, "")
        let stranger = LocalState.body(followingServer: snapshot, activeAccountId: "33333333-3333-3333-3333-333333333333")
        check("follower: an account the server does not have is unresolved", (stranger["activeResolved"] as? Bool) == false, "")

        // The review's failure: labels picked in a different order on each
        // machine. Signed in as Charm here; the server labelled Charm "P" and
        // Personal "C". A label match would call Personal active and could
        // answer "clear" about the wrong account.
        var swapped = snapshot
        swapped["accounts"] = [
            ["id": "1", "label": "C", "nickname": "Personal", "accountId": personal, "headroom": 94.0, "verdict": "Available", "isStale": false, "buckets": [:]],
            ["id": "2", "label": "P", "nickname": "Charm", "accountId": charm, "headroom": 0.0, "verdict": "Blocked", "isStale": false, "buckets": [:]],
        ]
        let swappedBody = LocalState.body(followingServer: swapped, activeAccountId: charm)
        let swappedRows = (swappedBody["accounts"] as? [[String: Any]]) ?? []
        let active = swappedRows.filter { ($0["isActive"] as? Bool) == true }
        check("follower: mismatched labels still mark the RIGHT account (by id)",
              active.count == 1 && (active.first?["nickname"] as? String) == "Charm", "\(active.map { $0["nickname"] ?? "?" })")

        // A server that does not know its accounts' ids (an old build, or a
        // profile outage) gives nothing to match: unresolved, never a label fallback.
        var anonymous = snapshot
        anonymous["accounts"] = (snapshot["accounts"] as! [[String: Any]]).map { row -> [String: Any] in
            var row = row; row.removeValue(forKey: "accountId"); return row
        }
        let anonBody = LocalState.body(followingServer: anonymous, activeAccountId: personal)
        check("follower: rows without account ids are unresolved — no fallback to label",
              (anonBody["activeResolved"] as? Bool) == false
              && ((anonBody["accounts"] as? [[String: Any]]) ?? []).allSatisfy { ($0["isActive"] as? Bool) == false }, "")

        // Two rows claiming one account is not an answer.
        var twice = snapshot
        twice["accounts"] = [
            ["id": "1", "label": "P", "nickname": "A", "accountId": personal, "headroom": 50.0, "verdict": "Available", "isStale": false, "buckets": [:]],
            ["id": "2", "label": "Q", "nickname": "B", "accountId": personal, "headroom": 50.0, "verdict": "Available", "isStale": false, "buckets": [:]],
        ]
        check("follower: two rows with one id is unresolved",
              (LocalState.body(followingServer: twice, activeAccountId: personal)["activeResolved"] as? Bool) == false, "")
        check("follower: a malformed account id is no identity",
              (LocalState.body(followingServer: snapshot, activeAccountId: "not-a-uuid")["activeResolved"] as? Bool) == false, "")

        let encoded = (try? JSONSerialization.data(withJSONObject: body)).map { String(decoding: $0, as: UTF8.self) } ?? ""
        check("follower: no token or email reaches the file", !encoded.lowercased().contains("token") && !encoded.contains("@"), "")

        // Account ids travel on the wire only when known, and never as a guess.
        let acct = Account(email: "someone@example.com", nickname: "Personal", label: "P", refreshToken: "x")
        let withId = PushPayload.body(accounts: [acct], states: [:], fableFirst: true, accountIds: [acct.id: personal])
        let withoutId = PushPayload.body(accounts: [acct], states: [:], fableFirst: true)
        check("wire: a known account id is sent", ((withId["accounts"] as? [[String: Any]])?.first?["accountId"] as? String) == personal, "")
        check("wire: an unknown account id is omitted, not invented",
              ((withoutId["accounts"] as? [[String: Any]])?.first?["accountId"]) == nil, "")
        check("identity: only a real UUID counts, lowercased",
              AccountIdentity.normalize(" \(personal.uppercased()) ") == personal
              && AccountIdentity.normalize("P") == nil && AccountIdentity.normalize("") == nil && AccountIdentity.normalize(nil) == nil, "")
    }

    // MARK: Start-up role

    static func startup(_ check: Check) {
        let other = Election.other(ServerInfo(machineId: "FLY", machine: "fly", since: nil))
        // live answer wins
        check("startup: live 'another machine is server' → never poll, whatever was remembered",
              !StartupRole.mayPoll(live: other, remembered: .server) && !StartupRole.mayPoll(live: other, remembered: nil), "")
        check("startup: live 'this machine' → poll, even if remembered follower",
              StartupRole.mayPoll(live: .thisMachine, remembered: .follower), "")
        check("startup: live 'unelected' → poll", StartupRole.mayPoll(live: .unelected, remembered: .follower), "")
        // web unreachable: memory decides
        check("startup: web unreachable + remembered follower → stays a follower (no poll, no refresh)",
              !StartupRole.mayPoll(live: nil, remembered: .follower), "")
        check("startup: web unreachable + remembered server → keeps polling",
              StartupRole.mayPoll(live: nil, remembered: .server), "")
        check("startup: web unreachable + remembered unelected → keeps polling",
              StartupRole.mayPoll(live: nil, remembered: .unelected), "")
        check("startup: nothing known at all → polls, as every install did before roles",
              StartupRole.mayPoll(live: nil, remembered: nil), "")
        check("startup: stances map from elections",
              RoleMemory.stance(for: .unelected) == .unelected && RoleMemory.stance(for: .thisMachine) == .server
              && RoleMemory.stance(for: other) == .follower, "")

        // Before every pass (Izu: "before each check, the clients should check
        // web (if connected) to make sure they're still the leader").
        check("prepass: live server (this machine) → poll", PrePass.mayPoll(hasKey: true, live: .thisMachine, remembered: .follower), "")
        check("prepass: live unelected → poll", PrePass.mayPoll(hasKey: true, live: .unelected, remembered: nil), "")
        check("prepass: live follower → do NOT poll", !PrePass.mayPoll(hasKey: true, live: other, remembered: .server), "")
        check("prepass: web unreachable + remembered server → poll (a blip does not stop a server)",
              PrePass.mayPoll(hasKey: true, live: nil, remembered: .server), "")
        check("prepass: web unreachable + remembered follower → do NOT poll",
              !PrePass.mayPoll(hasKey: true, live: nil, remembered: .follower), "")
        check("prepass: no key → the remembered role decides (today: poll)",
              PrePass.mayPoll(hasKey: false, live: nil, remembered: nil)
              && PrePass.mayPoll(hasKey: false, live: nil, remembered: .unelected)
              && !PrePass.mayPoll(hasKey: false, live: nil, remembered: .follower), "")

        // The memory survives a round trip, and caps what it keeps.
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("fm-role-\(UUID().uuidString)")
        let file = dir.appendingPathComponent("role.json")
        let keys = (0..<(RoleMemory.shownCap + 20)).map { "k\($0)" }
        RoleMemory(stance: .follower, updatedAt: Date(timeIntervalSince1970: 2_000_000_000), shownWarnings: keys).save(to: file)
        let back = RoleMemory.load(from: file)
        check("startup: a remembered follower reads back as a follower", back?.stance == .follower, "")
        check("startup: shown warnings persist (a restart does not re-show them), capped",
              back?.shownWarnings.count == RoleMemory.shownCap && back?.shownWarnings.last == keys.last, "\(back?.shownWarnings.count ?? -1)")
        check("startup: a missing role file is 'nothing remembered', not a crash",
              RoleMemory.load(from: dir.appendingPathComponent("nope.json")) == nil, "")
        // identity cache round trip, 0600
        let idFile = dir.appendingPathComponent("account-ids.json")
        let local = UUID()
        AccountIdentity.remember(local, accountId: "AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA", at: idFile)
        AccountIdentity.remember(UUID(), accountId: "garbage", at: idFile)
        let ids = AccountIdentity.load(from: idFile)
        let mode = (try? FileManager.default.attributesOfItem(atPath: idFile.path)[.posixPermissions] as? Int) ?? 0
        check("identity: remembered lowercased, garbage refused, file is 0600",
              ids == [local: "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa"] && mode == 0o600, "\(ids) mode \(String(mode, radix: 8))")
        try? FileManager.default.removeItem(at: dir)

        // One data directory for every command, wrapper or not.
        check("datadir: the env file's quoted value is read",
              DataDirConfig.parse("# x\nFABLEMETER_DATA_DIR='/data/fable meter'\n") == "/data/fable meter", "")
        check("datadir: unquoted and double-quoted forms read too",
              DataDirConfig.parse("FABLEMETER_DATA_DIR=/data/f") == "/data/f"
              && DataDirConfig.parse("FABLEMETER_DATA_DIR=\"/data/g\"") == "/data/g", "")
        check("datadir: commented or empty lines are not a directory",
              DataDirConfig.parse("# FABLEMETER_DATA_DIR=/x\nFABLEMETER_DATA_DIR=") == nil, "")

        // Label choice at promote: no duplicates, and a free default when the
        // email's letter is taken (the three-accounts-all-"I" trap).
        check("labels: a taken label is refused", !PromoteLabels.isFree("I", taken: ["I"]) && PromoteLabels.isFree("P", taken: ["I"]), "")
        check("labels: the automatic default never collides",
              !["I", "C"].contains(PromoteLabels.freeDefault(preferred: "I", nickname: "Izu", taken: ["I", "C"])), "")
        check("labels: the server's own label for this account wins when free",
              PromoteLabels.freeDefault(preferred: "C", nickname: "Izu", taken: ["P"]) == "C", "")
    }

    // MARK: Wire

    static func wire(_ check: Check) {
        let plain = PushPayload.body(accounts: [], states: [:], fableFirst: true)
        check("wire: without a machine id the payload is unchanged (old shape)", plain["machineId"] == nil && plain["warnings"] == nil, "")
        let w = ServerWarning(key: "k", title: "t", body: "b", firedAt: Date(timeIntervalSince1970: 0))
        let full = PushPayload.body(accounts: [], states: [:], fableFirst: true, machine: "fly", machineId: "ID", warnings: [w])
        check("wire: machineId travels", (full["machineId"] as? String) == "ID", "")
        check("wire: warnings travel with key, title, body, firedAt",
              ((full["warnings"] as? [[String: Any]])?.first?["firedAt"] as? String) == "1970-01-01T00:00:00Z", "")
        let url = WebConnect.oobURL(state: "abc")
        let q = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        check("wire: the paste-back connect URL asks for mode=oob with our state",
              url.path == "/connect" && q.contains(URLQueryItem(name: "mode", value: "oob")) && q.contains(URLQueryItem(name: "state", value: "abc")), url.absoluteString)
    }

    // MARK: Slack config

    static func slackConfig(_ check: Check) {
        let env = ["FABLEMETER_SLACK_TOKEN": "xoxb-test", "FABLEMETER_SLACK_CHANNEL": "C1"]
        check("slack: token + channel from the environment", Slack.config(environment: env) == SlackConfig(token: "xoxb-test", channel: "C1"), "")
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("fm-slack-\(UUID().uuidString).json")
        try? Data(#"{"token":"xoxb-file","channel":"C2"}"#.utf8).write(to: dir)
        defer { try? FileManager.default.removeItem(at: dir) }
        check("slack: a config file named by the environment",
              Slack.config(environment: ["FABLEMETER_SLACK_CONFIG": dir.path]) == SlackConfig(token: "xoxb-file", channel: "C2"), "")
        check("slack: half an environment pair is not a config",
              Slack.config(environment: ["FABLEMETER_SLACK_TOKEN": "x", "FABLEMETER_SLACK_CONFIG": "/nonexistent/x.json"]) == nil, "")
    }

    /// The saved-login health the CLI prints, and the reconnect it picks.
    static func savedLogins(_ check: Check) {
        let p = "11111111-1111-4111-8111-111111111111", c = "22222222-2222-4222-8222-222222222222"
        let json = #"{"accounts":{"11111111-1111-4111-8111-111111111111":{"status":"expired","live":true},"22222222-2222-4222-8222-222222222222":{"status":"ok","live":false},"33333333-3333-4333-8333-333333333333":{"status":"bogus"},"P":{"status":"expired"}}}"#
        let decoded = SavedLoginHealth.decode(Data(json.utf8))
        check("saved login: keyed by account UUID, and expired reads as signed out",
              decoded?[p]?.status == .expired && decoded?[p]?.isSignedOut == true && decoded?[p]?.isLive == true, "\(String(describing: decoded))")
        check("saved login: ok is not signed out", decoded?[c]?.isSignedOut == false, "")
        check("saved login: an unknown status is dropped, never guessed", decoded?["33333333-3333-4333-8333-333333333333"] == nil, "")
        check("saved login: a key that is not a UUID (a label) is dropped", decoded?["P"] == nil && decoded?.count == 2, "")
        check("saved login: not the helper's shape decodes to nothing", SavedLoginHealth.decode(Data("[]".utf8)) == nil, "")
        check("saved login: failure text drops the CLI prefix and keeps one line",
              SavedLoginHealth.failureLine("noise\nfablemeter swap: approval timed out\n") == "approval timed out", "")
        check("saved login: empty failure output still says something",
              SavedLoginHealth.failureLine("") == "Didn't finish", "")
    }
}
