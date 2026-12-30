import Foundation

/// The chat verbs Float needs, in whichever dialect the gateway speaks.
///
/// Hermes has two. The older one (`tui_gateway`'s own dispatcher) has a method per verb: `session.close`,
/// `session.undo`, `session.title`… The session authority (`hermes-gateway-v1`, announced as
/// `session_authority` in `gateway.ready`) has none of those. There, edits are a `session.mutate` fenced by
/// the chat's revision and execution generation, and Stop has to name the turn it stops.
final class SessionAPI {
    private let gateway: GatewayClient
    /// Session id → our subscription on the authority, which `session.detach` has to name.
    private var subscriptions: [String: String] = [:]

    init(gateway: GatewayClient) { self.gateway = gateway }

    func connectionReplaced() { subscriptions = [:] }

    /// Which dialect to use. Only known once connected, and it can change when the server restarts.
    private func canonical() async throws -> Bool {
        try await gateway.ensureConnected()
        return gateway.hasSessionAuthority
    }

    // MARK: Open and close

    func create(profile: String) async throws -> JSON {
        let source = try await canonical() ? "gui" : "desktop"
        let res = try await gateway.call("session.create", ["profile": profile, "source": source])
        return snapshot(res)
    }

    /// Older gateways take `inline_images: false` (images as "[image]" instead of data URIs);
    /// some refuse the key as `invalid_params`.
    private var resumeTakesInlineImages = true

    func resume(_ stored: String, profile: String) async throws -> JSON {
        var params: JSON = ["session_id": stored, "profile": profile]
        if try await canonical() {
            // The rows as Hermes displays them; the stored ones leave out what each tool call was for.
            params["display_projection"] = true
            return snapshot(try await gateway.call("session.resume", params))
        }
        if resumeTakesInlineImages { params["inline_images"] = false }
        do {
            return try await gateway.call("session.resume", params)
        } catch let e as RPCError where resumeTakesInlineImages && (e.code == 4001 || e.message.contains("invalid_params")) {
            resumeTakesInlineImages = false
            params.removeValue(forKey: "inline_images")
            return try await gateway.call("session.resume", params)
        }
    }

    /// Lets go of a chat. It stays in the list, and a turn still running keeps going.
    func close(_ sid: String) async throws {
        guard try await canonical() else { try await gateway.call("session.close", ["session_id": sid]); return }
        guard let sub = subscriptions.removeValue(forKey: sid) else { return }
        try await gateway.call("session.detach", ["session_id": sid, "subscription_id": sub])
    }

    /// Normalises an authority snapshot to what the older gateway returns.
    private func snapshot(_ res: JSON) -> JSON {
        guard gateway.hasSessionAuthority else { return res }
        var out = res
        if let sid = res["session_id"] as? String, let sub = res["subscription_id"] as? String { subscriptions[sid] = sub }
        if let rows = res["display_messages"] { out["messages"] = rows }
        return out
    }

    // MARK: Turns

    /// `submission` names this send, so Stop can find it before its turn starts.
    func submit(_ text: String, submission: String, voiceTurn: Bool, to sid: String) async throws {
        var params: JSON = ["session_id": sid, "text": text]
        if voiceTurn { params["voice_turn"] = true }
        if try await canonical() {
            params["submission_id"] = submission
            params["clarify_batch"] = true  // one card with all the questions, answered through `clarify.lock`
        }
        try await gateway.call("prompt.submit", params)
    }

    /// Stops the running turn, or withdraws `submission` if it is still queued. False if there was nothing to stop.
    @discardableResult
    func interrupt(_ sid: String, submission: String?) async throws -> Bool {
        guard try await canonical() else { try await gateway.call("session.interrupt", ["session_id": sid]); return true }
        for attempt in 0..<3 {
            let snap = try await fences(sid)
            let queued = (snap["pending"] as? [JSON] ?? []).first {
                $0["input_id"] as? String == submission && $0["status"] as? String == "queued"
            }
            do {
                if let submission, !submission.isEmpty, let id = queued?["admission_id"] as? String {
                    try await gateway.call("prompt.cancel", ["session_id": sid, "admission_id": id])
                    return true
                }
                guard snap["running"] as? Bool == true, let generation = Self.int(snap["execution_generation"]) else { return false }
                // hold_queue marks this as a person's Stop (it also pauses a /goal), without parking other people's input.
                try await gateway.call("session.interrupt", ["session_id": sid, "execution_generation": generation, "hold_queue": false])
                return true
            } catch let e as RPCError where e.isStaleFence && attempt < 2 {
                continue  // the queued message started, or the turn changed, between the two calls
            }
        }
        return false
    }

    /// Drops the last user turn if `matches` says it is the expected one.
    func undoLastTurn(_ sid: String, if matches: (JSON) -> Bool) async throws {
        guard let last = try await lastUserRow(sid), matches(last) else { return }
        guard try await canonical() else {
            try await gateway.call("session.undo", ["session_id": sid, "intent": "retry"])
            return
        }
        guard let row = Self.int(last["row_id"]) else {
            throw RPCError(code: 0, message: "Hermes hasn't saved that message yet. Try again in a moment.")
        }
        try await mutate(sid, "rewind", ["target_message_id": row])
    }

    func lastUserRow(_ sid: String) async throws -> JSON? {
        let res = try await gateway.call("session.history", ["session_id": sid])
        return (res["messages"] as? [JSON] ?? []).last { $0["role"] as? String == "user" }
    }

    // MARK: Prompts

    /// Answers an approval or question that arrived as an event (see `GatewayPrompt.generation`).
    func answer(_ prompt: GatewayPrompt, with answer: String) async throws {
        guard let generation = prompt.generation else { return }
        var params: JSON = ["session_id": prompt.sessionId, "execution_generation": generation, "prompt_id": prompt.id]
        guard case .approval = prompt.kind else {
            params["answer"] = answer
            try await gateway.call("clarify.respond", params)
            return
        }
        params["choice"] = answer
        // A card for several scheduled jobs has to name the ones allowed. It lists them all, so allow all.
        if !prompt.jobs.isEmpty, answer != "deny" { params["include"] = prompt.jobs }
        try await gateway.call("approval.respond", params)
    }

    // MARK: Chat list

    func list(profile: String, limit: Int) async throws -> [JSON] {
        guard try await canonical() else {
            return try await gateway.call("session.list", ["profile": profile, "limit": limit])["sessions"] as? [JSON] ?? []
        }
        // The authority splits the list: chats it holds, and closed or older ones it can reopen.
        func page(_ scope: String) async throws -> [JSON] {
            try await gateway.call("session.list", ["profile": profile, "limit": limit, "scope": scope, "picker": true])["sessions"] as? [JSON] ?? []
        }
        return Self.merge(live: try await page("live"), stored: try await page("stored"), limit: limit)
    }

    static func merge(live: [JSON], stored: [JSON], limit: Int) -> [JSON] {
        var seen = Set<String>()
        let rows = (live + stored).filter { row in (row["id"] as? String).map { seen.insert($0).inserted } ?? false }
        func active(_ row: JSON) -> Double {
            ((row["last_active_at"] as? NSNumber) ?? (row["started_at"] as? NSNumber))?.doubleValue ?? 0
        }
        return Array(rows.sorted { active($0) > active($1) }.prefix(limit))
    }

    /// The chat's title; sets it first when `newTitle` is given.
    func title(_ sid: String, set newTitle: String? = nil) async throws -> String? {
        if try await canonical() {
            guard let newTitle else { return try await gateway.call("session.info", ["session_id": sid])["title"] as? String }
            return try await mutate(sid, "rename", ["title": newTitle])["title"] as? String
        }
        var params: JSON = ["session_id": sid]
        if let newTitle { params["title"] = newTitle }
        return try await gateway.call("session.title", params)["title"] as? String
    }

    func archive(_ sid: String, profile: String) async throws {
        guard try await canonical() else {
            try await gateway.call("session.archive", ["session_id": sid, "archived": true, "profile": profile])
            return
        }
        try await mutate(sid, "archive", ["archived": true], profile: profile)
    }

    func delete(_ sid: String, profile: String) async throws {
        guard try await canonical() else {
            try await gateway.call("session.delete", ["session_id": sid, "profile": profile])
            return
        }
        try await mutate(sid, "delete", [:], profile: profile)
        subscriptions[sid] = nil
    }

    // MARK: Usage and model

    func usage(_ sid: String) async throws -> JSON {
        guard try await canonical() else { return try await gateway.call("session.usage", ["session_id": sid]) }
        return Self.usage(fromStats: try await gateway.call("session.stats", ["session_id": sid]))
    }

    /// `session.stats` counters under the names `session.usage` events use. Empty before the chat's first turn.
    static func usage(fromStats s: JSON) -> JSON {
        func n(_ key: String) -> Int { int(s[key]) ?? 0 }
        guard n("total_tokens") > 0 || n("last_prompt_tokens") > 0 else { return [:] }
        var out: JSON = ["input": n("input_tokens"), "output": n("output_tokens"), "reasoning": n("reasoning_tokens"),
                         "total": n("total_tokens"), "calls": n("api_calls"), "compressions": n("compression_count")]
        let max = n("context_length"), used = min(n("last_prompt_tokens"), max)
        if used > 0 {
            out["context_used"] = used
            out["context_max"] = max
            out["context_percent"] = Int((Double(used) / Double(max) * 100).rounded())
            out["context_estimated"] = (s["context_source"] as? String).map { $0 != "provider_usage" } ?? false
        }
        if n("prompt_tokens") > 0, n("cache_read_tokens") > 0 {
            out["cache_hit_pct"] = min(100, Int((Double(n("cache_read_tokens")) / Double(n("prompt_tokens")) * 100).rounded()))
        }
        return out
    }

    func setModel(_ model: String, provider: String, in sid: String) async throws {
        guard try await canonical() else {
            var params: JSON = ["key": "model", "value": "\(model) --provider \(provider)", "session_id": sid]
            if try await gateway.call("config.set", params)["confirm_required"] as? Bool == true {
                params["confirm_expensive_model"] = true
                try await gateway.call("config.set", params)
            }
            return
        }
        var payload: JSON = ["model": model]
        if !provider.isEmpty { payload["provider"] = provider }
        var res = try await mutate(sid, "model", payload)
        // A guarded (expensive) model: accept it once with the gateway's token, as config.set did.
        if res["status"] as? String == "confirmation_required", let token = res["confirm"] as? String {
            payload["confirm"] = token
            res = try await mutate(sid, "model", payload)
        }
        if res["status"] as? String == "confirmation_required" {
            throw RPCError(code: 0, message: res["confirm_message"] as? String ?? "Couldn't switch to \(model)")
        }
    }

    // MARK: Slash commands that are edits

    /// Typed commands the authority only accepts as an edit. Nil: run it as an ordinary slash command.
    func slashEdit(_ name: String, arg: String, in sid: String) async throws -> SlashEdit? {
        guard try await canonical() else {
            // The command runner there can't see the chat it is asked to branch; everything else it handles.
            guard name == "branch" || name == "fork" else { return nil }
            let res = try await gateway.call("session.branch", ["session_id": sid].merging(arg.isEmpty ? [:] : ["name": arg]) { $1 })
            guard let child = res["stored_session_id"] as? String else { return .output("Branched the chat.") }
            return .open(child)
        }
        switch name {
        case "compress":
            let res = try await mutate(sid, "compress", arg.isEmpty ? [:] : ["focus": arg])
            if let lines = res["lines"] as? [String], !lines.isEmpty { return .output(lines.joined(separator: "\n")) }
            return .output(res["status"] as? String == "noop" ? "Nothing to compress yet." : "Compressed the conversation.")
        case "branch", "fork":
            let res = try await mutate(sid, "branch", arg.isEmpty ? [:] : ["title": arg])
            guard let child = res["branched_session_id"] as? String else { return .output("Branched the chat.") }
            return .open(child)
        case "model":
            let words = arg.split(separator: " ").map(String.init)
            guard let model = words.first, !model.hasPrefix("-") else { return nil }
            if words.count == 1 { try await setModel(model, provider: "", in: sid) }
            else if words.count == 3, words[1] == "--provider" { try await setModel(model, provider: words[2], in: sid) }
            else { return nil }
            return .output("Switched to \(model).")
        default:
            return nil
        }
    }

    enum SlashEdit: Equatable { case output(String), open(String) }

    // MARK: Fenced edits

    /// Reads a chat's current revision, generation and queue, without its transcript.
    private func fences(_ sid: String, profile: String? = nil) async throws -> JSON {
        var params: JSON = ["session_id": sid, "omit_messages": true]
        if let profile { params["profile"] = profile }
        return snapshot(try await gateway.call("session.resume", params))
    }

    @discardableResult
    private func mutate(_ sid: String, _ operation: String, _ payload: JSON, profile: String? = nil) async throws -> JSON {
        let wasOpen = subscriptions[sid] != nil
        defer {
            // Reading the fences attaches us; don't keep listening to a chat that isn't open here.
            if !wasOpen, operation != "delete" { Task { try? await close(sid) } }
        }
        for attempt in 0..<3 {
            let snap = try await fences(sid, profile: profile)
            guard let revision = Self.int(snap["revision"]), let generation = Self.int(snap["execution_generation"]) else {
                throw RPCError(code: 0, message: "The gateway didn't report the chat's revision")
            }
            var params: JSON = ["session_id": sid, "request_id": UUID().uuidString, "operation": operation, "payload": payload,
                                "expected_revision": revision, "expected_generation": generation]
            if let profile { params["profile"] = profile }
            do {
                return try await gateway.call("session.mutate", params)
            } catch let e as RPCError where e.isStaleFence && attempt < 2 {
                continue  // something else changed the chat in between; nothing was written
            }
        }
        throw RPCError(code: 0, message: "The chat kept changing. Try again.")
    }

    private static func int(_ v: Any?) -> Int? { (v as? NSNumber)?.intValue }
}

extension RPCError {
    /// The authority refused because the chat moved on since we looked. Nothing was changed.
    var isStaleFence: Bool { ["revision_conflict", "stale_generation", "admission_started"].contains(message) }

    /// The authority's bare reason codes, in words.
    static func readable(_ message: String, detail: String?) -> String {
        if let detail, !detail.isEmpty, message == "unsupported_command" { return detail }
        switch message {
        case "session_busy": return "Hermes is still working in this chat. Stop it or wait, then try again."
        case "runtime_draining": return "Hermes is restarting. Try again in a moment."
        case "storage_unavailable": return "Hermes couldn't reach its storage. Try again in a moment."
        case "not_found": return "Hermes couldn't find that chat."
        case "unsupported_command": return "That command isn't available in this chat."
        default: return message
        }
    }
}
