import Foundation

// MARK: - Which account is being spent

/// Claude Code sessions switch accounts with `/login`, so "the active account"
/// is a fact about the machine that changes under us. It lives in
/// `~/.claude.json` under `oauthAccount.emailAddress`, which is the only field
/// read here: the credential itself sits in the keychain and is none of this
/// file's business.
///
/// **The honest limit, and every reader of the state file inherits it:** that
/// file is shared by every Claude Code session on the Mac and a `/login`
/// rewrites it in place. So it names the account of the most recent login, not
/// of the shell asking the question. Two sessions signed into different
/// accounts are indistinguishable here. Nothing in the environment carries a
/// per-session identity, so a caller that needs certainty passes `--account`
/// and a caller that does not gets the machine's best answer, clearly labelled.
enum ActiveAccount {
    static var claudeConfig: URL {
        Home.directory
            .appendingPathComponent(".claude.json")
    }

    /// Read-only, one field, and every failure is the same `nil`: an absent
    /// file, an unreadable one and a logged-out machine are all "cannot say",
    /// which is the answer that makes the guard refuse rather than guess.
    static func signedInEmail(at url: URL? = nil) -> String? {
        guard let data = try? Data(contentsOf: url ?? claudeConfig),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let oauth = json["oauthAccount"] as? [String: Any],
              let email = oauth["emailAddress"] as? String,
              !email.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return nil }
        return email
    }

    /// Claude Code's own record of the signed-in account's UUID
    /// (`oauthAccount.accountUuid`), read-only. The identity a follower matches
    /// on, since the server's rows carry the same UUID and never an address.
    static func signedInAccountId(at url: URL? = nil) -> String? {
        guard let data = try? Data(contentsOf: url ?? claudeConfig),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let oauth = json["oauthAccount"] as? [String: Any]
        else { return nil }
        return AccountIdentity.normalize(oauth["accountUuid"] as? String)
    }

    static func normalize(_ email: String) -> String {
        email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    /// Pure, so `--selftest` can drive every case without a home directory.
    ///
    /// Two accounts on one address returns `nil` rather than the first: an
    /// ambiguous answer to "which account is this shell spending" is not an
    /// answer, and the guard's job is to refuse exactly there.
    static func match(email: String?, accounts: [Account]) -> UUID? {
        guard let email else { return nil }
        let needle = normalize(email)
        guard !needle.isEmpty else { return nil }
        let hits = accounts.filter { normalize($0.email) == needle }
        return hits.count == 1 ? hits[0].id : nil
    }

    /// The account UUID decides first, because it is the identity a sign-in
    /// is checked against and survives an account with no address or two
    /// accounts on one address. The address is the fallback for rows whose
    /// UUID was never recorded. An ambiguous UUID is still not an answer.
    static func match(accountId: String?, email: String?, accounts: [Account], ids: [UUID: String]) -> UUID? {
        if let accountId = AccountIdentity.normalize(accountId) {
            let hits = accounts.filter { ids[$0.id] == accountId }
            if hits.count == 1 { return hits[0].id }
            if hits.count > 1 { return nil }
        }
        return match(email: email, accounts: accounts)
    }

    /// This machine's signed-in account among `accounts`, read fresh.
    static func localMatch(accounts: [Account]) -> UUID? {
        match(accountId: signedInAccountId(), email: signedInEmail(), accounts: accounts, ids: AccountIdentity.load())
    }
}

// MARK: - The local read rail

/// The snapshot other agents on this Mac read to answer "may I start this
/// job?". The same numbers the gauge is drawing, written to a plain file after
/// every completed poll pass.
///
/// **It lives in its own directory on purpose.** The app's Application Support
/// directory holds `accounts.json` — live, single-use refresh tokens that
/// rotate on every refresh — and the whole fleet pointing file tooling at that
/// directory is a hazard worth designing out rather than documenting. Nothing
/// anyone reads here sits beside a credential.
///
/// The body is `PushPayload`'s, not a second encoder: the web companion and the
/// local file are the same gauge state going to two places, and a second
/// encoder is a second chance to collapse null into zero.
enum LocalState {
    /// Set only by `fablemeter-server` on macOS, where the menu bar app already
    /// owns `~/.claude/fablemeter/state.json` and a second writer would clobber
    /// it. On Linux the server writes the path the fleet's helper reads.
    static var directoryOverride: URL?

    static var directory: URL {
        if let directoryOverride { return directoryOverride }
        return Home.directory
            .appendingPathComponent(".claude/fablemeter", isDirectory: true)
    }

    static var file: URL { directory.appendingPathComponent("state.json") }

    /// Pure. `activeID` is resolved by the caller, which is the only place the
    /// email exists — it is matched against and then dropped, never written.
    /// The payload carries labels, nicknames and numbers; an address is
    /// identity, and identity is not what a usage gauge owes its readers.
    static func body(
        accounts: [Account],
        states: [UUID: AccountState],
        fableFirst: Bool,
        activeID: UUID?,
        now: Date = Date(),
        accountIds: [UUID: String] = [:],
        fleet: FleetResult = .unknown(reason: .unreachable)
    ) -> [String: Any] {
        var payload = PushPayload.body(
            accounts: accounts, states: states, fableFirst: fableFirst, now: now,
            accountIds: accountIds
        )
        let rows = (payload["accounts"] as? [[String: Any]]) ?? []
        payload["accounts"] = rows.map { row -> [String: Any] in
            var row = row
            row["isActive"] = activeID != nil && (row["id"] as? String) == activeID?.uuidString
            return row
        }
        // Stated rather than inferred from the absence of an active row: a
        // reader must be able to tell "nobody is logged in" from "the logged-in
        // account is not one of these", and both from a stale file.
        payload["activeResolved"] = activeID != nil
        let match: Result<Int, FleetUnknownReason>
        switch fleet {
        case .resolved(let id):
            match = rows.firstIndex { ($0["id"] as? String) == id.uuidString }
                .map { .success($0) } ?? .failure(.unmappedName)
        case .unknown(let reason):
            match = .failure(reason)
        }
        return markingFleet(in: payload, match: match)
    }

    static func data(
        accounts: [Account],
        states: [UUID: AccountState],
        fableFirst: Bool,
        activeID: UUID?,
        now: Date = Date(),
        accountIds: [UUID: String] = [:],
        fleet: FleetResult = .unknown(reason: .unreachable)
    ) throws -> Data {
        try JSONSerialization.data(
            withJSONObject: body(
                accounts: accounts, states: states, fableFirst: fableFirst,
                activeID: activeID, now: now, accountIds: accountIds, fleet: fleet
            ),
            options: [.sortedKeys, .prettyPrinted]
        )
    }

    static func markingFleet(in payload: [String: Any], probe: FleetActive.Probe?) -> [String: Any] {
        let rows = (payload["accounts"] as? [[String: Any]]) ?? []
        let names = rows.map { (row: [String: Any]) -> (nickname: String, label: String) in
            (row["nickname"] as? String ?? "", row["label"] as? String ?? "")
        }
        return markingFleet(in: payload, match: FleetActive.resolveRow(probe, rows: names))
    }

    private static func markingFleet(
        in payload: [String: Any], match: Result<Int, FleetUnknownReason>
    ) -> [String: Any] {
        var payload = payload
        let rows = (payload["accounts"] as? [[String: Any]]) ?? []
        let fleetIndex: Int?
        switch match {
        case .success(let index):
            fleetIndex = index
            payload.removeValue(forKey: "fleetUnknownReason")
        case .failure(let reason):
            fleetIndex = nil
            payload["fleetUnknownReason"] = reason.rawValue
        }
        let macHits = rows.indices.filter { (rows[$0]["isActive"] as? Bool) == true }
        let macIndex = (payload["activeResolved"] as? Bool) == true && macHits.count == 1 ? macHits.first : nil
        payload["accounts"] = rows.enumerated().map { index, original in
            var row = original
            row["isMacLogin"] = macIndex == index
            row["isFleetActive"] = fleetIndex == index
            return row
        }
        payload["fleetResolved"] = fleetIndex != nil
        payload["fleetMismatch"] = fleetIndex != nil && macIndex != nil && fleetIndex != macIndex
        return payload
    }
}

/// Preserves the app's email-based guard identity on the local polling path.
@MainActor
final class LocalStateWriter {
    private let file = LocalStateFile()

    func write(accounts: [Account], states: [UUID: AccountState], fableFirst: Bool, fleetProbe: FleetActive.Probe?) {
        let activeID = ActiveAccount.match(email: ActiveAccount.signedInEmail(), accounts: accounts)
        file.write(accounts: accounts, states: states, fableFirst: fableFirst, activeID: activeID, fleetProbe: fleetProbe)
    }

    func write(
        followingServer snapshot: [String: Any], activeAccountId: String?, fromServer: Bool,
        fleetProbe: FleetActive.Probe?
    ) {
        file.write(followingServer: snapshot, activeAccountId: activeAccountId, fromServer: fromServer, fleetProbe: fleetProbe)
    }

    func updateFleet(_ probe: FleetActive.Probe?) { file.updateFleet(probe) }
}
