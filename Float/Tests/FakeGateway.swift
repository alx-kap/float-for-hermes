import Foundation
import Network

/// A tiny Hermes gateway on a loopback WebSocket. With `authority` it follows the session authority's rules
/// (Hermes 1.0.6–1.1.2): legacy verbs don't exist, unknown or missing keys are refused, edits are fenced.
@MainActor
final class FakeGateway {
    typealias Object = [String: Any]

    let authority: Bool
    private(set) var port: UInt16 = 0
    /// Every request received, in order.
    private(set) var calls: [(method: String, params: Object)] = []
    /// Frames the client sent in answer to a server request, by request id.
    private(set) var responses: [String: Object] = [:]
    /// Rows for `session.history` / `session.resume`.
    var rows: [Object] = []
    var prompts: [Object] = []
    var openRequests: [Object] = []
    var pending: [Object] = []
    var running = false
    var revision = 3
    var generation = 7
    /// Refuse this many edits as stale before accepting one.
    var staleRefusals = 0
    var live: [Object] = []
    var stored: [Object] = []
    var stats: Object = [:]
    var sendsReady = true

    private var listener: NWListener!
    private var connections: [NWConnection] = []

    init(authority: Bool) { self.authority = authority }

    func start() async throws {
        let params = NWParameters.tcp
        let ws = NWProtocolWebSocket.Options()
        ws.autoReplyPing = true
        params.defaultProtocolStack.applicationProtocols.insert(ws, at: 0)
        params.requiredInterfaceType = .loopback
        listener = try NWListener(using: params)
        listener.newConnectionHandler = { conn in Task { @MainActor in self.accept(conn) } }
        listener.start(queue: .main)
        for _ in 0..<200 where (listener.port?.rawValue ?? 0) == 0 { try await Task.sleep(for: .milliseconds(10)) }
        port = listener.port?.rawValue ?? 0
    }

    func stop() { dropConnections(); listener.cancel() }

    func dropConnections() {
        connections.forEach { $0.cancel() }
        connections = []
    }

    func methods(_ name: String) -> [Object] { calls.filter { $0.method == name }.map(\.params) }

    func event(_ type: String, _ payload: Object, session: String = "s1") {
        send(["jsonrpc": "2.0", "method": "event",
              "params": ["type": type, "session_id": session, "payload": payload, "execution_generation": generation]])
    }

    func request(_ id: String, _ method: String, _ params: Object) {
        send(["jsonrpc": "2.0", "id": id, "method": method, "params": params])
    }

    private func accept(_ conn: NWConnection) {
        connections.append(conn)
        conn.stateUpdateHandler = { state in
            guard case .ready = state else { return }
            Task { @MainActor in
                guard self.sendsReady else { return }
                self.event("gateway.ready", self.authority ? ["session_authority": true] : [:], session: "")
            }
        }
        conn.start(queue: .main)
        receive(conn)
    }

    private func receive(_ conn: NWConnection) {
        conn.receiveMessage { data, _, _, error in
            Task { @MainActor in
                if let data, let obj = try? JSONSerialization.jsonObject(with: data) as? Object { self.handle(obj) }
                if error == nil, data != nil { self.receive(conn) }
            }
        }
    }

    private func send(_ obj: Object) {
        guard let data = try? JSONSerialization.data(withJSONObject: obj), let conn = connections.last else { return }
        let context = NWConnection.ContentContext(identifier: "text", metadata: [NWProtocolWebSocket.Metadata(opcode: .text)])
        conn.send(content: data, contentContext: context, completion: .idempotent)
    }

    private func handle(_ obj: Object) {
        guard let method = obj["method"] as? String else {
            if let id = obj["id"] as? String { responses[id] = obj }
            return
        }
        let params = obj["params"] as? Object ?? [:]
        calls.append((method, params))
        var reply: Object = ["jsonrpc": "2.0", "id": obj["id"] ?? NSNull()]
        do { reply["result"] = try authority ? authorityResult(method, params) : legacyResult(method, params) }
        catch let e as Refusal { reply["error"] = ["code": e.code, "message": e.message, "data": ["reason": e.message]] as Object }
        catch { reply["error"] = ["code": 0, "message": "\(error)"] }
        send(reply)
    }

    private struct Refusal: Error { var code = 4001; let message: String }

    // MARK: The session authority

    /// Method → (required keys, optional keys), from Hermes's `tui_gateway/contracts/canonical*.py`.
    private static let contract: [String: (Set<String>, Set<String>)] = [
        "client.capabilities": ([], ["server_requests"]),
        "session.create": ([], ["source", "profile", "request_id"]),
        "session.resume": ([], ["session_id", "profile", "omit_messages", "display_projection", "source"]),
        "session.detach": (["session_id", "subscription_id"], ["end_reason"]),
        "session.info": (["session_id"], []),
        "session.stats": (["session_id"], []),
        "session.history": (["session_id"], ["profile"]),
        "session.context_breakdown": (["session_id"], []),
        "session.list": ([], ["profile", "limit", "scope", "picker"]),
        "session.interrupt": (["session_id", "execution_generation"], ["hold_queue"]),
        "session.mutate": (["session_id", "request_id", "expected_revision", "operation", "payload"], ["expected_generation", "profile"]),
        "prompt.submit": (["session_id", "text", "submission_id"], ["voice_turn", "clarify_batch"]),
        "prompt.cancel": (["session_id", "admission_id"], []),
        "approval.respond": (["session_id", "execution_generation", "prompt_id", "choice"], ["include"]),
        "clarify.respond": (["session_id", "execution_generation", "prompt_id", "answer"], []),
        "clarify.lock": (["request_id", "question_id", "answer"], []),
        "config.get": (["key"], ["session_id"]),
        "config.set": (["key", "value"], ["session_id"]),
        "model.options": ([], ["profile", "session_id", "explicit_only"]),
        "profiles.list": ([], ["include_sessions"]),
    ]

    private func authorityResult(_ method: String, _ p: Object) throws -> Object {
        guard let (required, optional) = Self.contract[method] else { throw Refusal(code: -32601, message: "unknown method: \(method)") }
        let keys = Set(p.keys)
        guard required.isSubset(of: keys), keys.isSubset(of: required.union(optional)) else { throw Refusal(message: "invalid_params") }
        switch method {
        case "session.create":
            guard ["cli", "tui", "gui", "acp", "tool", "oneshot"].contains(p["source"] as? String ?? "cli") else { throw Refusal(message: "invalid_params") }
            return snapshot(p)
        case "session.resume": return snapshot(p)
        case "session.info": return ["title": "Authority title"]
        case "session.stats": return stats
        case "session.history": return ["messages": rows, "count": rows.count]
        case "session.list": return ["sessions": p["scope"] as? String == "stored" ? stored : live]
        case "session.interrupt":
            guard p["execution_generation"] as? Int == generation else { throw Refusal(message: "stale_generation") }
            return [:]
        case "session.mutate":
            if staleRefusals > 0 { staleRefusals -= 1; revision += 1; throw Refusal(message: "revision_conflict") }
            guard p["expected_revision"] as? Int == revision else { throw Refusal(message: "revision_conflict") }
            guard p["expected_generation"] as? Int == generation else { throw Refusal(message: "stale_generation") }
            revision += 1
            let payload = p["payload"] as? Object ?? [:]
            if p["operation"] as? String == "model", payload["model"] as? String == "pricey", payload["confirm"] == nil {
                return ["status": "confirmation_required", "confirm": "tok", "confirm_message": "Expensive"]
            }
            return ["session_id": p["session_id"]!, "operation": p["operation"]!, "revision": revision].merging(payload) { a, _ in a }
        case "clarify.lock": return ["status": "ok"]
        default: return [:]
        }
    }

    private func snapshot(_ p: Object) -> Object {
        let sid = p["session_id"] as? String ?? "s1"
        let omit = p["omit_messages"] as? Bool == true
        var out: Object = ["session_id": sid, "stored_session_id": sid, "subscription_id": "sub-\(sid)", "revision": revision,
                           "execution_generation": generation, "running": running, "pending": pending, "prompts": prompts,
                           "open_requests": openRequests, "info": Object(), "messages": omit ? [] : rows]
        if p["display_projection"] as? Bool == true { out["display_messages"] = rows }
        return out
    }

    // MARK: The older gateway

    private func legacyResult(_ method: String, _ p: Object) throws -> Object {
        if p["submission_id"] != nil || p["clarify_batch"] != nil { throw Refusal(code: 4000, message: "invalid params") }
        switch method {
        case "session.create", "session.resume": return ["session_id": "s1", "stored_session_id": "stored1", "messages": rows, "running": running]
        case "session.history": return ["messages": rows]
        case "session.list": return ["sessions": live]
        case "session.title": return ["title": p["title"] as? String ?? "Legacy title"]
        case "session.mutate", "session.detach", "session.stats", "session.info", "prompt.cancel":
            throw Refusal(code: -32601, message: "unknown method: \(method)")
        default: return [:]
        }
    }
}
