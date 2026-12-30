import XCTest

/// Drives the real `ChatStore` against `FakeGateway`, in both of Hermes's dialects.
@MainActor
final class GatewayTests: XCTestCase {
    private var gateway: FakeGateway!
    private var store: ChatStore!

    private func start(authority: Bool, prepare: (FakeGateway) -> Void = { _ in }) async throws {
        gateway = FakeGateway(authority: authority)
        prepare(gateway)
        try await gateway.start()
        Preferences.shared.gatewayURL = "http://127.0.0.1:\(gateway.port)"
        Preferences.shared.profile = "default"
        Preferences.shared.speakReplies = false
        store = ChatStore()
        try store.auth.signInForTests(token: "test")
    }

    override func tearDown() async throws {
        store?.gateway.disconnect()
        gateway?.stop()
        UserDefaults.standard.removeObject(forKey: "storedSession:\(Preferences.shared.gatewayURL):default")
    }

    private func wait(_ what: String, _ timeout: Double = 5, file: StaticString = #filePath, line: UInt = #line,
                      until done: () -> Bool) async {
        let end = Date().addingTimeInterval(timeout)
        while !done(), Date() < end { try? await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(done(), "timed out: \(what)", file: file, line: line)
    }

    private func send(_ text: String) async {
        store.draft = text
        store.send()
        let before = gateway.methods("prompt.submit").count
        await wait("submit") { gateway.methods("prompt.submit").count > before }
    }

    private func finish(_ text: String, status: String = "complete") {
        gateway.event("message.start", [:])
        gateway.event("message.delta", ["text": text])
        gateway.event("message.complete", ["text": text, "status": status])
    }

    private func user(_ text: String, row: Int) -> [String: Any] { ["role": "user", "text": text, "row_id": row] }

    // MARK: Authority

    func testAuthorityTurn() async throws {
        try await start(authority: true)
        await send("hello")
        XCTAssertNotNil(gateway.methods("prompt.submit")[0]["submission_id"])
        gateway.event("session.info", ["running": false, "pending": [["status": "queued"]]])
        gateway.event("message.start", [:])
        gateway.event("thinking.delta", ["text": "(◕‿◕) pondering..."])
        gateway.event("reasoning.delta", ["text": "Real thought"])
        await wait("reasoning") { store.messages.last?.reasoning == "Real thought" }
        XCTAssertTrue(store.isBusy)
        finish("Hi!")
        await wait("reply") { !store.isBusy }
        XCTAssertEqual(store.messages.map(\.text), ["hello", "Hi!"])
        XCTAssertNil(store.lastError)
    }

    func testFailedTurnOffersRetry() async throws {
        try await start(authority: true)
        await send("hello")
        finish("The provider said no.", status: "error")
        await wait("failure") { store.messages.last?.failed == true }
        XCTAssertEqual(store.messages.last?.text, "The provider said no.")
        XCTAssertFalse(store.isBusy)
    }

    func testStopNamesTheRunningTurn() async throws {
        try await start(authority: true)
        await send("long one")
        gateway.running = true
        gateway.event("message.start", [:])
        await wait("streaming") { store.messages.last?.isStreaming == true }
        store.interrupt()
        await wait("interrupt") { !gateway.methods("session.interrupt").isEmpty }
        XCTAssertEqual(gateway.methods("session.interrupt")[0]["execution_generation"] as? Int, 7)
    }

    func testStopWithdrawsAQueuedMessage() async throws {
        try await start(authority: true)
        await send("queued one")
        let submission = gateway.methods("prompt.submit")[0]["submission_id"]!
        gateway.pending = [["input_id": "someone-else", "status": "queued", "admission_id": "a0"],
                           ["input_id": submission, "status": "queued", "admission_id": "a1"]]
        store.interrupt()
        await wait("cancel") { !gateway.methods("prompt.cancel").isEmpty }
        XCTAssertEqual(gateway.methods("prompt.cancel")[0]["admission_id"] as? String, "a1")
        XCTAssertTrue(gateway.methods("session.interrupt").isEmpty)
    }

    func testStopWhenNothingRunsUnsticksTheChat() async throws {
        try await start(authority: true)
        await send("lost ending")
        gateway.event("message.start", [:])
        await wait("streaming") { store.messages.last?.isStreaming == true }
        store.interrupt()  // the gateway says nothing is running
        await wait("settled") { !store.isBusy }
        XCTAssertEqual(store.messages.last?.isStreaming, false)
    }

    func testRegenerateRewindsTheRightMessage() async throws {
        try await start(authority: true)
        await send("again")
        finish("One")
        await wait("reply") { !store.isBusy }
        gateway.rows = [user("older", row: 1), ["role": "assistant", "text": "x", "row_id": 2], user("again", row: 5)]
        store.regenerate()
        await wait("resubmit") { gateway.methods("prompt.submit").count == 2 }
        let edit = try XCTUnwrap(gateway.methods("session.mutate").first)
        XCTAssertEqual(edit["operation"] as? String, "rewind")
        XCTAssertEqual((edit["payload"] as? [String: Any])?["target_message_id"] as? Int, 5)
        XCTAssertEqual(gateway.methods("prompt.submit")[1]["text"] as? String, "again")
    }

    func testRegenerateLeavesAnotherMessageAlone() async throws {
        try await start(authority: true)
        await send("mine")
        finish("One")
        await wait("reply") { !store.isBusy }
        gateway.rows = [user("someone else's", row: 9)]
        store.regenerate()
        await wait("resubmit") { gateway.methods("prompt.submit").count == 2 }
        XCTAssertTrue(gateway.methods("session.mutate").isEmpty)
    }

    func testEditsRetryWhenTheChatMovedOn() async throws {
        try await start(authority: true) { $0.staleRefusals = 2 }
        _ = try await store.ensureSession()
        let title = try await store.api.title("s1", set: "Plans")
        XCTAssertEqual(title, "Plans")
        XCTAssertEqual(gateway.methods("session.mutate").count, 3)
    }

    func testArchiveAndDelete() async throws {
        try await start(authority: true)
        try await store.api.archive("other", profile: "default")
        try await store.api.delete("other", profile: "default")
        XCTAssertEqual(gateway.methods("session.mutate").map { $0["operation"] as? String }, ["archive", "delete"])
        await wait("detach") { gateway.methods("session.detach").count == 1 }  // it was never open here
    }

    func testExpensiveModelIsConfirmedOnce() async throws {
        try await start(authority: true)
        _ = try await store.ensureSession()
        try await store.api.setModel("pricey", provider: "p", in: "s1")
        let payloads = gateway.methods("session.mutate").map { $0["payload"] as? [String: Any] }
        XCTAssertEqual(payloads.map { $0?["confirm"] as? String }, [nil, "tok"])
    }

    func testListMergesLiveAndStoredChats() async throws {
        try await start(authority: true) {
            $0.live = [["id": "a", "message_count": 2, "started_at": 10, "last_active_at": 20, "source": "local", "preview": "Hi"]]
            $0.stored = [["id": "b", "message_count": 1, "started_at": 30, "source": "gui"], ["id": "a", "message_count": 2]]
        }
        await store.refreshSessions()
        XCTAssertEqual(store.sessions.map(\.id), ["b", "a"])
        XCTAssertEqual(store.sessions.map(\.displayTitle), ["New Chat", "Hi"])
        XCTAssertEqual(store.sessions.compactMap(\.sourceLabel), [])
    }

    func testUsageFromStats() async throws {
        try await start(authority: true) {
            $0.stats = ["input_tokens": 900, "output_tokens": 20, "total_tokens": 920, "last_prompt_tokens": 32_000,
                        "context_length": 128_000, "context_source": "provider_usage", "prompt_tokens": 1000, "cache_read_tokens": 250]
        }
        _ = try await store.ensureSession()
        await wait("usage") { store.usage != nil }
        XCTAssertEqual(store.usage?.contextPercent, 25)
        XCTAssertEqual(store.usage?.cacheHitPercent, 25)
        XCTAssertEqual(store.usage?.contextEstimated, false)
    }

    func testReopenedChatShowsToolsAndFailures() async throws {
        try await start(authority: true) {
            $0.rows = [["role": "user", "text": "run it"], ["role": "tool", "name": "terminal", "context": "ls -l", "tool_call_id": "t"],
                       ["role": "assistant", "text": "Didn't work", "display_kind": "failed_turn"],
                       ["role": "user", "text": "secret", "display_kind": "hidden"]]
        }
        UserDefaults.standard.set("s1", forKey: "storedSession:\(Preferences.shared.gatewayURL):default")
        _ = try await store.ensureSession()
        XCTAssertEqual(store.messages.count, 2)
        XCTAssertEqual(store.messages[1].tools.first?.name, "terminal")
        XCTAssertEqual(store.messages[1].tools.first?.preview, "ls -l")
        XCTAssertTrue(store.messages[1].failed)
    }

    func testMessageTypedWhileTheChatIsStillOpeningIsKept() async throws {
        try await start(authority: true) { $0.rows = [["role": "user", "text": "old"], ["role": "assistant", "text": "reply"]] }
        UserDefaults.standard.set("s1", forKey: "storedSession:\(Preferences.shared.gatewayURL):default")
        await send("quick one")
        XCTAssertEqual(store.messages.map(\.text), ["old", "reply", "quick one"])
        XCTAssertTrue(store.isBusy)
    }

    // MARK: Prompts

    func testApprovalEvent() async throws {
        try await start(authority: true)
        _ = try await store.ensureSession()
        gateway.event("approval.request", ["prompt_id": "p1", "execution_generation": 7, "command": "rm x", "description": "delete",
                                           "choices": ["once", "deny"], "jobs": [["index": 1, "name": "Backup"], ["index": 2, "name": "Report"]]])
        await wait("card") { store.activePrompt != nil }
        guard case .approval(let command, _, let choices) = store.activePrompt!.kind else { return XCTFail("not an approval") }
        XCTAssertTrue(command.contains("Backup") && command.contains("Report"))
        XCTAssertEqual(choices, ["once", "deny"])
        store.respondToApproval("once")
        await wait("answer") { !gateway.methods("approval.respond").isEmpty }
        XCTAssertEqual(gateway.methods("approval.respond")[0]["include"] as? [Int], [1, 2])
        XCTAssertNil(store.activePrompt)
        XCTAssertNil(store.lastError)
    }

    func testQuestionWaitingInAReopenedChat() async throws {
        try await start(authority: true) {
            $0.running = true
            $0.prompts = [["kind": "clarify", "prompt_id": "q1", "execution_generation": 7, "question": "Which color?",
                           "choices": ["Red (Recommended)", "Blue"], "multi_select": false]]
        }
        _ = try await store.ensureSession()
        XCTAssertTrue(store.isBusy)
        XCTAssertEqual(store.activeQuestion?.choices, ["Red", "Blue"])
        store.answerClarify("Blue")
        await wait("answer") { !gateway.methods("clarify.respond").isEmpty }
        XCTAssertEqual(gateway.methods("clarify.respond")[0]["answer"] as? String, "Blue")
    }

    func testPromptAnsweredElsewhereGoesAway() async throws {
        try await start(authority: true)
        _ = try await store.ensureSession()
        gateway.event("approval.request", ["prompt_id": "p1", "execution_generation": 7, "command": "x"])
        await wait("card") { store.activePrompt != nil }
        gateway.event("approval.settled", ["prompt_id": "p1"])
        await wait("gone") { store.activePrompt == nil }
    }

    func testServerRequestStillAnsweredWithAResponse() async throws {
        try await start(authority: true)
        _ = try await store.ensureSession()
        gateway.request("srq-1", "sudo", ["session_id": "s1", "command": "ls"])
        await wait("card") { store.activePrompt != nil }
        store.answerSecret("pw")
        await wait("response") { gateway.responses["srq-1"] != nil }
        XCTAssertEqual((gateway.responses["srq-1"]?["result"] as? [String: Any])?["value"] as? String, "pw")
    }

    // MARK: Connection

    func testReconnectReopensTheChat() async throws {
        try await start(authority: true)
        await send("long one")
        gateway.event("message.start", [:])
        await wait("streaming") { store.messages.last?.isStreaming == true }
        gateway.rows = [user("long one", row: 1), ["role": "assistant", "text": "Finished while away"]]
        gateway.dropConnections()
        await wait("caught up", 8) { store.messages.last?.text == "Finished while away" }
        XCTAssertFalse(store.isBusy)
    }

    func testConnectTimeoutIsReported() async throws {
        try await start(authority: true) { $0.sendsReady = false }
        store.gateway.connectTimeout = 0.3
        do {
            try await store.gateway.ensureConnected()
            XCTFail("connected without gateway.ready")
        } catch { XCTAssertEqual(error.localizedDescription, "Timed out connecting to Hermes") }
    }

    // MARK: Older gateways

    func testLegacyDialect() async throws {
        try await start(authority: false) { $0.live = [["id": "stored1", "message_count": 1, "title": "Old"]] }
        await send("hello")
        finish("Hi")
        await wait("reply") { !store.isBusy }
        gateway.rows = [["role": "user", "text": "hello"]]
        store.regenerate()
        await wait("resubmit") { gateway.methods("prompt.submit").count == 2 }
        XCTAssertEqual(gateway.methods("session.undo").count, 1)
        store.interrupt()
        await wait("interrupt") { !gateway.methods("session.interrupt").isEmpty }
        try await store.api.archive("stored1", profile: "default")
        let title = try await store.api.title("s1", set: "New")
        XCTAssertEqual(title, "New")
        XCTAssertEqual(gateway.methods("session.archive").count, 1)
        XCTAssertNil(store.lastError)
        XCTAssertTrue(gateway.methods("session.mutate").isEmpty)
    }
}
