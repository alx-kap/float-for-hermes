import XCTest

/// Runs Float's chat code against a real Hermes. Skipped unless you point it at one:
///
///   TEST_RUNNER_FLOAT_LIVE_GATEWAY=http://127.0.0.1:9555 TEST_RUNNER_FLOAT_LIVE_TOKEN=… xcodebuild test …
///
/// It creates, renames and deletes chats and sends prompts, so use a throwaway Hermes (its own `HERMES_HOME`,
/// `HERMES_DASHBOARD_SESSION_TOKEN` set) with a model that echoes, never your own.
@MainActor
final class LiveGatewayTests: XCTestCase {
    private var store: ChatStore!

    override func setUp() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let url = env["FLOAT_LIVE_GATEWAY"], let token = env["FLOAT_LIVE_TOKEN"] else {
            throw XCTSkip("Set FLOAT_LIVE_GATEWAY and FLOAT_LIVE_TOKEN to run against a real Hermes")
        }
        Preferences.shared.gatewayURL = url
        Preferences.shared.profile = "default"
        Preferences.shared.speakReplies = false
        store = ChatStore()
        try store.auth.signInForTests(token: token)
        store.newChat()
        _ = try await store.ensureSession()
    }

    override func tearDown() async throws {
        store?.gateway.disconnect()
        UserDefaults.standard.removeObject(forKey: "storedSession:\(Preferences.shared.gatewayURL):default")
    }

    private func wait(_ what: String, _ timeout: Double = 20, file: StaticString = #filePath, line: UInt = #line,
                      until done: () -> Bool) async throws {
        let end = Date().addingTimeInterval(timeout)
        while !done(), Date() < end { try await Task.sleep(for: .milliseconds(20)) }
        if !done() {
            XCTFail("timed out: \(what); error: \(store.lastError ?? "none"), messages: \(store.messages.map(\.text))", file: file, line: line)
            throw CancellationError()
        }
    }

    private func say(_ text: String) async throws {
        store.draft = text
        store.send()
        try await wait("reply to \(text)") { !store.isBusy && store.messages.last?.role == .assistant }
    }

    func testChatLifecycle() async throws {
        let id = try XCTUnwrap(store.currentStoredId)
        try await say("first message")
        XCTAssertTrue(store.messages.last!.text.contains("first message"))
        XCTAssertGreaterThan(store.usage?.contextMax ?? 0, 0)
        try await say("second message")

        store.regenerate()
        try await wait("regenerated") { !store.isBusy && store.messages.count == 4 }
        store.beginEdit()
        store.draft = "edited message"
        store.send()
        try await wait("edited") { !store.isBusy && store.messages.last?.text.contains("edited message") == true }

        let title = "Live test \(UUID().uuidString.prefix(8))"  // Hermes refuses a title already in use
        store.renameCurrentChat(title)
        try await wait("renamed") { store.sessions.first { $0.id == id }?.title == title }
        XCTAssertNil(store.lastError)

        // Leave it, and come back: the server must have exactly the turns we kept.
        store.newChat()
        try await wait("new chat") { store.sessionId != nil && store.currentStoredId != id }
        await store.refreshSessions()
        store.openSession(try XCTUnwrap(store.sessions.first { $0.id == id }))
        try await wait("reopened") { store.currentStoredId == id && store.sessionId != nil && !store.isOpeningSession }
        XCTAssertEqual(store.messages.filter { $0.role == .user }.map(\.text), ["first message", "edited message"])
        XCTAssertEqual(store.currentTitle, title)

        store.deleteSession(try XCTUnwrap(store.sessions.first { $0.id == id }))
        try await wait("deleted") { store.sessionId != nil && store.currentStoredId != id }
        try await Task.sleep(for: .seconds(1))
        await store.refreshSessions()
        XCTAssertFalse(store.sessions.contains { $0.id == id })
        XCTAssertNil(store.lastError)
    }

    func testStop() async throws {
        store.draft = "SLOW please"
        store.send()
        try await wait("streaming") { store.messages.last?.role == .assistant && !store.messages.last!.text.isEmpty }
        store.interrupt()
        try await wait("stopped", 5) { !store.isBusy }
        XCTAssertNil(store.lastError)
        try await say("still works")
    }

    func testApprovalAndToolHistory() async throws {
        store.draft = "TOOL:rm -rf /private/tmp/float-live-test-does-not-exist"
        store.send()
        try await wait("approval") { store.activePrompt != nil }
        store.respondToApproval("once")
        try await wait("reply") { !store.isBusy }
        let id = try XCTUnwrap(store.currentStoredId)
        store.newChat()
        try await wait("new chat") { store.sessionId != nil && store.currentStoredId != id }
        store.openSession(id: id, title: "")
        try await wait("reopened") { store.messages.count == 2 }
        XCTAssertEqual(store.messages[1].tools.first?.name, "terminal")
        XCTAssertTrue(store.messages[1].tools.first?.preview.contains("float-live-test") == true)
        XCTAssertNil(store.lastError)
    }

    func testQuestionsSurviveADroppedConnection() async throws {
        store.draft = "ASK: something"
        store.send()
        try await wait("question") { store.activeQuestion != nil }
        store.gateway.disconnect()
        let again = ChatStore()
        try again.auth.signInForTests(token: ProcessInfo.processInfo.environment["FLOAT_LIVE_TOKEN"]!)
        store = again
        _ = try await store.ensureSession()
        try await wait("question again") { store.activeQuestion != nil }
        XCTAssertTrue(store.isBusy)
        while let q = store.activeQuestion {
            store.answerClarify(q.choices[0])
            try await wait("next") { store.activeQuestion != q }
        }
        try await wait("reply") { !store.isBusy }
        XCTAssertNil(store.lastError)
    }

    func testSlashCommandsAndModel() async throws {
        try await say("something to work with")
        store.runSlash("/status")
        try await wait("status") { store.messages.last?.role == .notice }
        store.runSlash("/undo")
        try await wait("undone") { store.messages.isEmpty }
        try await wait("text back") { store.draft == "something to work with" }
        try await say("one more")
        store.runSlash("/model fake-model-2 --provider custom")
        try await wait("model") { store.currentModel == "fake-model-2" }
        store.setThinking(.high)
        try await say("after switching")
        store.runSlash("/compress")
        try await wait("compressed") { store.messages.last?.text != "/compress" }
        XCTAssertEqual(store.messages.last?.role, .notice, store.messages.last?.text ?? "")
        let parent = store.sessionId
        store.runSlash("/branch Side quest \(UUID().uuidString.prefix(8))")
        try await wait("branched") { store.sessionId != nil && store.sessionId != parent && !store.isOpeningSession }
        XCTAssertTrue(store.messages.contains { $0.text == "after switching" })
        XCTAssertNil(store.lastError)
    }

    func testAttachments() async throws {
        store.addAttachments([Attachment.pasted("pasted notes")])
        try await say("read this")
        XCTAssertTrue(store.messages[0].sentPrompt?.contains("@file:") == true)

        let png = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg==")!
        store.addAttachments([Attachment(url: nil, name: "dot.png", data: png, isImage: true)])
        try await say("and look at this")
        let row = try await store.api.lastUserRow(XCTUnwrap(store.sessionId))
        XCTAssertEqual(ChatStore.userDisplay(row?["text"] as? String ?? "").1.count, 1)
        XCTAssertNil(store.lastError)
    }
}
