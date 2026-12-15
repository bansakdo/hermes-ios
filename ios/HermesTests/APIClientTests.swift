import XCTest
@testable import Hermes

final class StubURLProtocol: URLProtocol {
    nonisolated(unsafe) static var handler: ((URLRequest) throws -> (Int, Data))?
    nonisolated(unsafe) static var lastRequest: URLRequest?
    nonisolated(unsafe) static var lastBody: Data?
    nonisolated(unsafe) static var responseHeaders: [String: String]?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.lastRequest = request
        if let stream = request.httpBodyStream {
            stream.open()
            var data = Data()
            var buf = [UInt8](repeating: 0, count: 1024)
            while stream.hasBytesAvailable {
                let n = stream.read(&buf, maxLength: buf.count)
                if n <= 0 { break }
                data.append(buf, count: n)
            }
            stream.close()
            Self.lastBody = data
        } else {
            Self.lastBody = request.httpBody
        }
        do {
            let (status, data) = try Self.handler!(request)
            let resp = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: Self.responseHeaders)!
            client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }
    override func stopLoading() {}
}

final class APIClientTests: XCTestCase {
    private var suite: String!
    private var keychain: Keychain!
    private var settings: AppSettings!
    private var client: APIClient!

    override func setUpWithError() throws {
        suite = "hermes.tests.\(UUID().uuidString)"
        keychain = Keychain(service: suite)
        settings = AppSettings(defaults: UserDefaults(suiteName: suite)!, keychain: keychain)
        settings.serverURL = URL(string: "https://h/app")!
        try settings.saveToken("t")
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [StubURLProtocol.self]
        client = APIClient(settings: settings, session: URLSession(configuration: cfg))
        StubURLProtocol.handler = nil
        StubURLProtocol.lastBody = nil
        StubURLProtocol.responseHeaders = nil
    }

    override func tearDown() {
        try? keychain.set("", for: "token")
        UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
    }

    private func stub(_ status: Int, _ json: String) {
        StubURLProtocol.handler = { _ in (status, Data(json.utf8)) }
    }

    func testMemory409ChangedMapsToMemoryError() async {
        stub(409, #"{"error":"changed"}"#)
        do { _ = try await client.addMemory(name: "p", target: .user, content: "x", allProfiles: false); XCTFail() }
        catch { XCTAssertEqual(error as? APIError, .memory("changed")) }
    }

    func testMemorySettings409StaleEtagStaysConflict() async {
        stub(409, #"{"error":"stale etag"}"#)
        do {
            _ = try await client.saveMemorySettings(name: "p", etag: "e", memoryEnabled: true, userEnabled: nil, writeApproval: nil)
            XCTFail()
        } catch { XCTAssertEqual(error as? APIError, .conflict(nil)) }
    }

    func testMemorySettingsBodyUsesServerKeys() async throws {
        stub(200, #"{"profile":"p","etag":"e2","write_approval":false,"pending":0,"targets":{"user":{"enabled":false,"limit":1375,"chars":0,"entries":[]},"memory":{"enabled":true,"limit":2200,"chars":0,"entries":[]}}}"#)
        _ = try await client.saveMemorySettings(name: "p", etag: "e", memoryEnabled: nil, userEnabled: false, writeApproval: nil)
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(StubURLProtocol.lastBody)) as? [String: Any])
        XCTAssertEqual(body["user_profile_enabled"] as? Bool, false)
        XCTAssertNil(body["user_enabled"])
        XCTAssertEqual(Set(body.keys), ["etag", "user_profile_enabled"])
    }

    func testMemory422AndAllScopeBody() async throws {
        stub(422, #"{"error":"over_limit"}"#)
        do { _ = try await client.addMemory(name: "p", target: .user, content: "x", allProfiles: true); XCTFail() }
        catch { XCTAssertEqual(error as? APIError, .memory("over_limit")) }
        let body = try JSONSerialization.jsonObject(with: StubURLProtocol.lastBody ?? Data()) as? [String: Any]
        XCTAssertEqual(body?["scope"] as? String, "all")
    }

    func testMemory501MapsToUnsupported() async {
        stub(501, #"{"error":"memory_unsupported"}"#)
        do { _ = try await client.profileMemory(name: "p"); XCTFail() }
        catch { XCTAssertEqual(error as? APIError, .memory("memory_unsupported")) }
    }

    func testPrompt422ReturnsPromptFailedWithPrompt() async {
        stub(422, #"{"error":"over_limit","prompt":{"id":"p_1","kind":"memory","chat_id":"","state":"open","created_at":"t","payload":{"error":"over_limit"}}}"#)
        do { _ = try await client.answerPrompt(id: "p_1", choice: "approve", text: nil); XCTFail() }
        catch {
            guard case APIError.promptFailed(let p?) = error else { return XCTFail("\(error)") }
            XCTAssertEqual(p.id, "p_1")
            XCTAssertEqual(p.payload.error, "over_limit")
        }
    }

    func testProfileNamedMemoryxOnOtherRoutesIsNotMemoryMapped() async {
        stub(409, #"{"error":"changed"}"#)
        do { _ = try await client.saveProfileSoul(name: "memoryx", text: "t", etag: "e"); XCTFail() }
        catch { XCTAssertEqual(error as? APIError, .conflict(nil)) }
        stub(422, #"{"error":"over_limit"}"#)
        do { _ = try await client.saveProfileSoul(name: "memory", text: "t", etag: "e"); XCTFail() }
        catch { XCTAssertEqual(error as? APIError, .server(422)) }
    }

    func testQueryPlusIsPercentEncoded() async throws {
        StubURLProtocol.handler = { _ in (200, Data(#"{"messages":[]}"#.utf8)) }
        _ = try await client.messages(chatId: "c_1", since: "2026-11-14T09:00:00.000000+09:00", before: nil, after: nil, around: nil)
        let url = try XCTUnwrap(StubURLProtocol.lastRequest?.url?.absoluteString)
        XCTAssertTrue(url.contains("since=2026-11-14T09:00:00.000000%2B09:00"), url)
        XCTAssertFalse(url.contains("+"), url)
    }

    private let oneMessage = #"{"id":"m_1","chat_id":"c_1","role":"assistant","content":"x","status":"final","created_at":"2026-11-14T09:00:00.000000+09:00","updated_at":"2026-11-14T09:00:00.000000+09:00"}"#

    func testMessagesPageReadsWindowFlags() async throws {
        stub(200, #"{"messages":[\#(oneMessage)],"has_older":true,"has_newer":false}"#)
        let page = try await client.messages(chatId: "c_1", since: nil, before: nil, after: nil, around: nil)
        XCTAssertEqual(page.messages.map(\.id), ["m_1"])
        XCTAssertEqual(page.hasOlder, true)
        XCTAssertEqual(page.hasNewer, false)
    }

    func testMessagesPageFromOldServerHasNilFlags() async throws {
        stub(200, #"{"messages":[\#(oneMessage)]}"#)
        let page = try await client.messages(chatId: "c_1", since: nil, before: nil, after: nil, around: nil)
        XCTAssertEqual(page.messages.count, 1)
        XCTAssertNil(page.hasOlder)
        XCTAssertNil(page.hasNewer)
    }

    func testMessagesSendsLimitOnlyWhenGiven() async throws {
        StubURLProtocol.handler = { _ in (200, Data(#"{"messages":[]}"#.utf8)) }
        _ = try await client.messages(chatId: "c_1", since: nil, before: "2026-11-14T09:00:00.000000+09:00",
                                      after: nil, around: nil, limit: 20)
        var url = try XCTUnwrap(StubURLProtocol.lastRequest?.url?.absoluteString)
        XCTAssertTrue(url.contains("limit=20"), url)
        _ = try await client.messages(chatId: "c_1", since: nil, before: nil, after: nil, around: nil)
        url = try XCTUnwrap(StubURLProtocol.lastRequest?.url?.absoluteString)
        XCTAssertFalse(url.contains("limit="), url)
    }

    func testMessagesSendsAfterAndAroundQuery() async throws {
        StubURLProtocol.handler = { _ in (200, Data(#"{"messages":[]}"#.utf8)) }
        _ = try await client.messages(chatId: "c_1", since: nil, before: nil,
                                      after: "2026-11-14T09:00:00.000000+09:00", around: nil)
        var url = try XCTUnwrap(StubURLProtocol.lastRequest?.url?.absoluteString)
        XCTAssertTrue(url.contains("after=2026-11-14T09:00:00.000000%2B09:00"), url)
        XCTAssertFalse(url.contains("around="), url)
        _ = try await client.messages(chatId: "c_1", since: nil, before: nil, after: nil, around: "m_7")
        url = try XCTUnwrap(StubURLProtocol.lastRequest?.url?.absoluteString)
        XCTAssertTrue(url.contains("around=m_7"), url)
        XCTAssertFalse(url.contains("after="), url)
    }

    @MainActor
    func testTokenSaveFailureKeepsServerURL() {
        struct FailingStore: TokenStoring {
            func get(_ account: String) -> String? { nil }
            func set(_ value: String, for account: String) throws { throw KeychainError(status: -1) }
        }
        let s = AppSettings(defaults: UserDefaults(suiteName: suite)!, keychain: FailingStore())
        s.serverURL = URL(string: "https://old/app")!
        XCTAssertThrowsError(try s.save(serverURL: URL(string: "https://new/app")!, token: "tok"))
        XCTAssertEqual(s.serverURL.absoluteString, "https://old/app")
        XCTAssertEqual(s.token, "")
    }

    func testModelsDecode() async throws {
        let json = #"{"default":{"provider":"codex","model":"gpt-6.1-sol","reasoning":"medium"},"providers":[{"slug":"codex","name":"OpenAI Codex","models":[{"id":"gpt-6.1-sol","supports_reasoning":true,"reasoning_known":false,"efforts":[{"value":"low","label":"low"}],"default_effort":"medium"}]}]}"#
        StubURLProtocol.handler = { _ in (200, Data(json.utf8)) }
        let catalog = try await client.models()
        XCTAssertEqual(StubURLProtocol.lastRequest?.url?.path, "/app/models")
        XCTAssertEqual(catalog.defaultModel.model, "gpt-6.1-sol")
        let m = try XCTUnwrap(catalog.providers.first?.models.first)
        XCTAssertTrue(m.supportsReasoning)
        XCTAssertFalse(m.reasoningKnown)
        XCTAssertEqual(m.efforts, [ReasoningEffort(value: "low", label: "low")])
        XCTAssertEqual(m.defaultEffort, "medium")
    }

    func testSettingsPutBodyAndDecode() async throws {
        StubURLProtocol.handler = { _ in (200, Data(#"{"model":{"provider":"codex","id":"gpt-6-luna"},"reasoning":null}"#.utf8)) }
        let got = try await client.updateSettings(chatId: "c_1", ChatSettings(model: ModelRef(provider: "codex", id: "gpt-6-luna"), reasoning: nil))
        XCTAssertEqual(StubURLProtocol.lastRequest?.httpMethod, "PUT")
        XCTAssertEqual(StubURLProtocol.lastRequest?.url?.path, "/app/conversations/c_1/settings")
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(StubURLProtocol.lastBody)) as? [String: Any])
        XCTAssertEqual((body["model"] as? [String: String]), ["provider": "codex", "id": "gpt-6-luna"])
        XCTAssertTrue(body["reasoning"] is NSNull)
        XCTAssertEqual(got.model?.id, "gpt-6-luna")
        StubURLProtocol.handler = { _ in (200, Data(#"{"model":null,"reasoning":"low"}"#.utf8)) }
        let read = try await client.settings(chatId: "c_1")
        XCTAssertEqual(read, ChatSettings(model: nil, reasoning: "low"))
    }

    func testStopPostsAndDecodesResult() async throws {
        StubURLProtocol.handler = { _ in (200, Data(#"{"stopped":true}"#.utf8)) }
        let stopped = try await client.stop(chatId: "c_1")
        XCTAssertTrue(stopped)
        XCTAssertEqual(StubURLProtocol.lastRequest?.httpMethod, "POST")
        XCTAssertEqual(StubURLProtocol.lastRequest?.url?.path, "/app/conversations/c_1/stop")
    }

    func testCancelQueuedMapsStatuses() async throws {
        StubURLProtocol.handler = { _ in (204, Data()) }
        try await client.cancelQueued(messageId: "m_1")
        XCTAssertEqual(StubURLProtocol.lastRequest?.httpMethod, "DELETE")
        XCTAssertEqual(StubURLProtocol.lastRequest?.url?.path, "/app/messages/m_1")
        StubURLProtocol.handler = { _ in (409, Data(#"{"error":"already sent"}"#.utf8)) }
        do { try await client.cancelQueued(messageId: "m_1"); XCTFail("409는 실패") }
        catch let e as APIError { XCTAssertEqual(e, .conflict(nil)) }
    }

    func testDecodesConversations() async throws {
        let json = """
        {"conversations":[{"chat_id":"c_1","title":null,"summary":null,"created_at":"2026-11-14T00:00:00Z",\
        "last_active_at":"2026-11-14T00:01:00Z","archived":0,"last_message":"안녕"}]}
        """
        StubURLProtocol.handler = { _ in (200, Data(json.utf8)) }
        let list = try await client.conversations()
        XCTAssertEqual(list.count, 1)
        XCTAssertEqual(list[0].chatId, "c_1")
        XCTAssertEqual(list[0].id, "c_1")
        XCTAssertEqual(list[0].lastMessage, "안녕")
        XCTAssertNil(list[0].title)
    }

    func testConversationDecodesPinnedArchivedDefaults() throws {
        let dec = JSONDecoder(); dec.keyDecodingStrategy = .convertFromSnakeCase
        let base = #"{"chat_id":"c_1","created_at":"a","last_active_at":"b","archived":%d%@}"#
        let plain = try dec.decode(Conversation.self, from: Data(String(format: base, 0, "").utf8))
        XCTAssertFalse(plain.pinned)
        XCTAssertFalse(plain.isArchived)
        let both = try dec.decode(Conversation.self, from: Data(String(format: base, 1, #","pinned":true"#).utf8))
        XCTAssertTrue(both.pinned)
        XCTAssertTrue(both.isArchived)
        let env = try dec.decode(ConversationsEnvelope.self, from: Data(#"{"conversations":[]}"#.utf8))
        XCTAssertEqual(env.archivedCount, 0)
        let env2 = try dec.decode(ConversationsEnvelope.self, from: Data(#"{"conversations":[],"archived_count":4}"#.utf8))
        XCTAssertEqual(env2.archivedCount, 4)
    }

    func testConversationsPageSendsArchivedQuery() async throws {
        StubURLProtocol.handler = { _ in (200, Data(#"{"conversations":[],"archived_count":2}"#.utf8)) }
        let page = try await client.conversationsPage(archived: true)
        XCTAssertEqual(page.archivedCount, 2)
        XCTAssertEqual(StubURLProtocol.lastRequest?.url?.query, "archived=1")
        _ = try await client.conversationsPage(archived: false)
        XCTAssertNil(StubURLProtocol.lastRequest?.url?.query)
    }

    func testSearchResultsDecode() async throws {
        let json = #"""
        {"conversations":[],"messages":[{"id":"m_1","chat_id":"c_1","title":null,"snippet":"…NAS…",
        "created_at":"2026-11-14T00:00:00Z","archived":true}]}
        """#
        StubURLProtocol.handler = { _ in (200, Data(json.utf8)) }
        let r = try await client.search(query: "NAS")
        XCTAssertEqual(r.messages.first, MessageHit(id: "m_1", chatId: "c_1", title: nil, snippet: "…NAS…",
                                                    createdAt: "2026-11-14T00:00:00Z", archived: true))
        XCTAssertEqual(StubURLProtocol.lastRequest?.url?.path, "/app/search")
        XCTAssertEqual(StubURLProtocol.lastRequest?.url?.query, "q=NAS")
        XCTAssertNil(r.messages.first?.profile, "M13 이전 서버는 profile을 보내지 않는다")
    }

    func testSearchMessageHitDecodesProfile() async throws {
        let json = #"""
        {"conversations":[],"messages":[{"id":"m_1","chat_id":"c_1","title":"t","snippet":"s",
        "created_at":"2026-11-19T00:00:00Z","archived":false,"profile":"research-dev","attachments":[]},
        {"id":"m_2","chat_id":"c_2","title":"t","snippet":"s","created_at":"2026-11-19T00:00:00Z","archived":false,
        "profile":null,"attachments":[]}]}
        """#
        StubURLProtocol.handler = { _ in (200, Data(json.utf8)) }
        let r = try await client.search(query: "s")
        XCTAssertEqual(r.messages.map(\.profile), ["research-dev", nil])
    }

    func testDeleteConversationSendsDelete() async throws {
        StubURLProtocol.handler = { _ in (204, Data()) }
        try await client.deleteConversation(chatId: "c_1")
        XCTAssertEqual(StubURLProtocol.lastRequest?.httpMethod, "DELETE")
        XCTAssertEqual(StubURLProtocol.lastRequest?.url?.path, "/app/conversations/c_1")
    }

    func testUpdateConversationBodyOmitsNil() async throws {
        StubURLProtocol.handler = { _ in
            (200, Data(#"{"chat_id":"c_1","created_at":"a","last_active_at":"b","archived":0,"pinned":true}"#.utf8))
        }
        let c = try await client.updateConversation(chatId: "c_1", title: nil, archived: nil, pinned: true)
        XCTAssertTrue(c.pinned)
        XCTAssertEqual(StubURLProtocol.lastRequest?.httpMethod, "PATCH")
        let body = try JSONSerialization.jsonObject(with: XCTUnwrap(StubURLProtocol.lastBody)) as? [String: Any]
        XCTAssertEqual(body?["pinned"] as? Bool, true)
        XCTAssertNil(body?["title"])
        XCTAssertNil(body?["archived"])
    }

    func testSendPostsBodyWithBearer() async throws {
        let json = """
        {"chat_id":"c_9","routed":"new","message":{"id":"m1","chat_id":"c_9","role":"user","content":"hi",\
        "status":"final","created_at":"a","updated_at":"b","platform_message_id":null,"client_msg_id":"k1"}}
        """
        StubURLProtocol.handler = { _ in (202, Data(json.utf8)) }
        let resp = try await client.send(chatId: nil, text: "hi", clientMsgId: "k1", route: true)
        XCTAssertEqual(resp.chatId, "c_9")
        XCTAssertEqual(resp.message?.role, .user)
        XCTAssertEqual(resp.message?.clientMsgId, "k1")
        let req = try XCTUnwrap(StubURLProtocol.lastRequest)
        XCTAssertEqual(req.httpMethod, "POST")
        XCTAssertEqual(req.url?.absoluteString, "https://h/app/messages")
        XCTAssertEqual(req.value(forHTTPHeaderField: "Authorization"), "Bearer t")
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(StubURLProtocol.lastBody)) as? [String: Any])
        XCTAssertEqual(body["text"] as? String, "hi")
        XCTAssertEqual(body["client_msg_id"] as? String, "k1")
        XCTAssertTrue(body["chat_id"] is NSNull)
        XCTAssertEqual(body["route"] as? Bool, true)
    }

    func testUploadMultipartBody() async throws {
        let json = #"{"id":"a1","kind":"file","name":"로그 100%.txt","mime":"text/plain","size":5}"#
        StubURLProtocol.handler = { _ in (201, Data(json.utf8)) }
        nonisolated(unsafe) var fractions: [Double] = []
        defer { XCTAssertEqual(fractions.last, 1, "끝나면 진행률 1을 보고한다") }
        let draft = DraftAttachment(kind: "file", name: "로그 100%.txt", data: Data("hello".utf8), mime: "text/plain")
        let uploaded = try await client.upload(draft) { fractions.append($0) }
        XCTAssertEqual(uploaded, Attachment(id: "a1", kind: "file", name: "로그 100%.txt", mime: "text/plain", size: 5))
        let req = try XCTUnwrap(StubURLProtocol.lastRequest)
        XCTAssertEqual(req.httpMethod, "POST")
        XCTAssertEqual(req.url?.absoluteString, "https://h/app/attachments")
        XCTAssertEqual(req.value(forHTTPHeaderField: "Authorization"), "Bearer t")
        let type = try XCTUnwrap(req.value(forHTTPHeaderField: "Content-Type"))
        XCTAssertTrue(type.hasPrefix("multipart/form-data; boundary="))
        let boundary = String(type.dropFirst("multipart/form-data; boundary=".count))
        let body = try XCTUnwrap(String(data: XCTUnwrap(StubURLProtocol.lastBody), encoding: .utf8))
        XCTAssertTrue(body.hasPrefix("--\(boundary)\r\n"))
        XCTAssertTrue(body.hasSuffix("\r\n--\(boundary)--\r\n"))
        XCTAssertTrue(body.contains(#"name="file""#))
        // 서버가 한 번 퍼센트 디코딩하므로 이름은 인코딩해 보낸다(한글·공백·% 모두).
        XCTAssertTrue(body.contains(#"filename="%EB%A1%9C%EA%B7%B8%20100%25.txt""#), body)
        XCTAssertTrue(body.contains("Content-Type: text/plain\r\n\r\nhello\r\n"))
    }

    func testUploadMapsServerErrors() async throws {
        let draft = DraftAttachment(kind: "file", name: "a.pdf", data: Data("x".utf8), mime: "application/pdf")
        StubURLProtocol.handler = { _ in (413, Data("{}".utf8)) }
        do { _ = try await client.upload(draft) { _ in }; XCTFail("413은 실패여야 함") } catch {
            XCTAssertEqual(error as? APIError, .server(413))
        }
    }

    func testSendIncludesAttachmentIdsOnlyWhenPresent() async throws {
        let json = #"{"chat_id":"c_9","routed":"existing","message":{"id":"m1","chat_id":"c_9","role":"user","content":"","status":"final","created_at":"a","updated_at":"b","client_msg_id":"k1","attachments":[{"id":"a1","kind":"image","name":"x.jpg","mime":"image/jpeg","size":3}]}}"#
        StubURLProtocol.handler = { _ in (201, Data(json.utf8)) }
        let resp = try await client.send(chatId: "c_9", text: "", clientMsgId: "k1", route: false, attachmentIds: ["a1", "a2"])
        XCTAssertEqual(resp.message?.attachments.first?.id, "a1")
        var body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(StubURLProtocol.lastBody)) as? [String: Any])
        XCTAssertEqual(body["attachment_ids"] as? [String], ["a1", "a2"])
        _ = try await client.send(chatId: "c_9", text: "x", clientMsgId: "k2", route: false)
        body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(StubURLProtocol.lastBody)) as? [String: Any])
        XCTAssertNil(body["attachment_ids"])
    }

    func testAttachmentDataSendsBearerAndReturnsBytes() async throws {
        StubURLProtocol.handler = { _ in (200, Data([1, 2, 3])) }
        let data = try await client.attachmentData(id: "a1")
        XCTAssertEqual(data, Data([1, 2, 3]))
        XCTAssertEqual(StubURLProtocol.lastRequest?.url?.absoluteString, "https://h/app/attachments/a1")
        XCTAssertEqual(StubURLProtocol.lastRequest?.value(forHTTPHeaderField: "Authorization"), "Bearer t")
    }

    func testMessageDecodesAttachmentsDefaultEmpty() throws {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let plain = #"{"id":"m1","chat_id":"c","role":"user","content":"hi","status":"final","created_at":"a","updated_at":"b"}"#
        XCTAssertEqual(try decoder.decode(ChatMessage.self, from: Data(plain.utf8)).attachments, [])
        let with = #"{"id":"m1","chat_id":"c","role":"user","content":"","status":"final","created_at":"a","updated_at":"b","attachments":[{"id":"a1","kind":"file","name":"n.pdf","mime":"application/pdf","size":9}]}"#
        let m = try decoder.decode(ChatMessage.self, from: Data(with.utf8))
        XCTAssertEqual(m.attachments, [Attachment(id: "a1", kind: "file", name: "n.pdf", mime: "application/pdf", size: 9)])
    }

    func testDecodesAskResponseWithoutMessage() async throws {
        let json = #"{"chat_id":null,"message":null,"routed":"ask","candidate":{"chat_id":"c_1","title":null,"confidence":0.6}}"#
        StubURLProtocol.handler = { _ in (200, Data(json.utf8)) }
        let resp = try await client.send(chatId: nil, text: "hi", clientMsgId: "k1", route: true)
        XCTAssertNil(resp.chatId)
        XCTAssertNil(resp.message)
        XCTAssertEqual(resp.routed, "ask")
        XCTAssertEqual(resp.candidate?.chatId, "c_1")
        XCTAssertEqual(resp.candidate?.confidence, 0.6)
    }

    /// 자동 라우팅된 메시지의 재시도 응답: message에 route_candidate(JSON 문자열)가 실려 와도 디코딩되고 candidate가 온다.
    func testDecodesRetriedAutoRouteWithStoredCandidate() async throws {
        let json = """
        {"chat_id":"c_1","routed":"existing","message":{"id":"m1","chat_id":"c_1","role":"user","content":"hi",\
        "status":"final","created_at":"a","updated_at":"b","platform_message_id":null,"client_msg_id":"k1",\
        "dispatch_state":"delivered","route_candidate":"{\\"chat_id\\": \\"c_1\\", \\"title\\": \\"NAS\\", \\"confidence\\": 0.9}"},\
        "candidate":{"chat_id":"c_1","title":"NAS","confidence":0.9}}
        """
        StubURLProtocol.handler = { _ in (202, Data(json.utf8)) }
        let resp = try await client.send(chatId: nil, text: "hi", clientMsgId: "k1", route: true)
        XCTAssertEqual(resp.message?.id, "m1")
        XCTAssertEqual(resp.candidate, RouteCandidate(chatId: "c_1", title: "NAS", confidence: 0.9))
    }

    func testSendIncludesProfileOnlyWhenGiven() async throws {
        let json = #"{"chat_id":"c_9","routed":"new","message":{"id":"m1","chat_id":"c_9","role":"user","content":"x","status":"final","created_at":"a","updated_at":"b","client_msg_id":"k1"},"profile":"ops","profile_route":"chosen","profile_candidates":[]}"#
        StubURLProtocol.handler = { _ in (202, Data(json.utf8)) }
        let resp = try await client.send(chatId: nil, text: "x", clientMsgId: "k1", route: true, profile: "ops")
        XCTAssertEqual(resp.profile, "ops")
        XCTAssertEqual(resp.profileRoute, "chosen")
        var body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(StubURLProtocol.lastBody)) as? [String: Any])
        XCTAssertEqual(body["profile"] as? String, "ops")
        _ = try await client.send(chatId: nil, text: "x", clientMsgId: "k2", route: true)
        body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(StubURLProtocol.lastBody)) as? [String: Any])
        XCTAssertNil(body["profile"], "자동이면 profile을 보내지 않는다")
    }

    func testSendIncludesModelAndReasoningOnlyWhenSet() async throws {
        let json = #"{"chat_id":"c_9","routed":"new","message":{"id":"m1","chat_id":"c_9","role":"user","content":"x","status":"final","created_at":"a","updated_at":"b","client_msg_id":"k1"}}"#
        StubURLProtocol.handler = { _ in (202, Data(json.utf8)) }
        _ = try await client.send(chatId: nil, text: "x", clientMsgId: "k1", route: false, profile: "default",
                                  settings: ChatSettings(model: ModelRef(provider: "openai", id: "gpt-x"), reasoning: "high"))
        var body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(StubURLProtocol.lastBody)) as? [String: Any])
        XCTAssertEqual(body["model"] as? [String: String], ["provider": "openai", "id": "gpt-x"])
        XCTAssertEqual(body["reasoning"] as? String, "high")
        _ = try await client.send(chatId: nil, text: "x", clientMsgId: "k2", route: false, profile: "default",
                                  settings: ChatSettings(model: nil, reasoning: "low"))
        body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(StubURLProtocol.lastBody)) as? [String: Any])
        XCTAssertNil(body["model"], "고르지 않은 쪽은 키를 보내지 않는다")
        XCTAssertEqual(body["reasoning"] as? String, "low")
        _ = try await client.send(chatId: nil, text: "x", clientMsgId: "k3", route: true)
        body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(StubURLProtocol.lastBody)) as? [String: Any])
        XCTAssertNil(body["model"])
        XCTAssertNil(body["reasoning"])
    }

    func testSendIncludesSecretOnlyForANewChat() async throws {
        let json = #"{"chat_id":"s_1","routed":"new","message":{"id":"m1","chat_id":"s_1","role":"user","content":"x","status":"final","created_at":"a","updated_at":"b","client_msg_id":"k1"}}"#
        StubURLProtocol.handler = { _ in (202, Data(json.utf8)) }
        _ = try await client.send(chatId: nil, text: "x", clientMsgId: "k1", route: false, secret: true)
        var body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(StubURLProtocol.lastBody)) as? [String: Any])
        XCTAssertEqual(body["secret"] as? Bool, true)
        _ = try await client.send(chatId: "s_1", text: "x", clientMsgId: "k2", route: false, secret: true)
        body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(StubURLProtocol.lastBody)) as? [String: Any])
        XCTAssertNil(body["secret"], "있는 대화에는 보내지 않는다")
        _ = try await client.send(chatId: nil, text: "x", clientMsgId: "k3", route: true)
        body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(StubURLProtocol.lastBody)) as? [String: Any])
        XCTAssertNil(body["secret"])
    }

    func testSecretProfileMissingConflict() async throws {
        StubURLProtocol.handler = { _ in (409, Data(#"{"error":"secret_profile_missing"}"#.utf8)) }
        do {
            _ = try await client.send(chatId: nil, text: "x", clientMsgId: "k1", route: false, secret: true)
            XCTFail("거절돼야 한다")
        } catch {
            XCTAssertEqual(error as? APIError, .secretProfileMissing)
        }
    }

    func testDeleteSecretConversations() async throws {
        StubURLProtocol.handler = { _ in (200, Data(#"{"deleted":3}"#.utf8)) }
        let n = try await client.deleteSecretConversations()
        XCTAssertEqual(n, 3)
        XCTAssertEqual(StubURLProtocol.lastRequest?.httpMethod, "DELETE")
        XCTAssertEqual(StubURLProtocol.lastRequest?.url?.path, "/app/conversations/secret")
    }

    func testSendIncludesViaOnlyForVoiceAndReadsItBack() async throws {
        let json = #"{"chat_id":"c_9","routed":"existing","message":{"id":"m1","chat_id":"c_9","role":"user","content":"x","status":"final","created_at":"a","updated_at":"b","client_msg_id":"k1","via":"voice"}}"#
        StubURLProtocol.handler = { _ in (202, Data(json.utf8)) }
        let resp = try await client.send(chatId: "c_9", text: "x", clientMsgId: "k1", route: false, via: "voice")
        XCTAssertEqual(resp.message?.via, "voice")
        XCTAssertEqual(resp.message?.isVoice, true)
        var body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(StubURLProtocol.lastBody)) as? [String: Any])
        XCTAssertEqual(body["via"] as? String, "voice")
        _ = try await client.send(chatId: "c_9", text: "x", clientMsgId: "k2", route: false)
        body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(StubURLProtocol.lastBody)) as? [String: Any])
        XCTAssertNil(body["via"], "글로 보낸 메시지는 via를 보내지 않는다")
    }

    func testTTSPostsTextAndReturnsBytesWithContentType() async throws {
        let bytes = Data([0xFF, 0xF3, 0x28, 0xC4])
        StubURLProtocol.responseHeaders = ["Content-Type": "audio/mpeg"]
        StubURLProtocol.handler = { _ in (200, bytes) }
        let audio = try await client.tts(text: "안녕하세요.")
        XCTAssertEqual(audio, ServerAudio(data: bytes, contentType: "audio/mpeg"))
        let req = try XCTUnwrap(StubURLProtocol.lastRequest)
        XCTAssertEqual(req.httpMethod, "POST")
        XCTAssertEqual(req.url?.absoluteString, "https://h/app/tts")
        XCTAssertEqual(req.value(forHTTPHeaderField: "Authorization"), "Bearer t")
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(StubURLProtocol.lastBody)) as? [String: Any])
        XCTAssertEqual(body["text"] as? String, "안녕하세요.")
    }

    func testTTSErrorsMapToStatus() async {
        for (status, expected) in [(501, APIError.server(501)), (502, .server(502)), (503, .server(503)), (400, .badRequest("too long"))] {
            StubURLProtocol.handler = { _ in (status, Data(#"{"error":"too long"}"#.utf8)) }
            do {
                _ = try await client.tts(text: "x")
                XCTFail("\(status)은 던진다")
            } catch {
                XCTAssertEqual(error as? APIError, expected)
            }
        }
    }

    func testTTSInfoDecodes() async throws {
        StubURLProtocol.handler = { _ in (200, Data(#"{"provider":"edge","available":true}"#.utf8)) }
        let info = try await client.ttsInfo()
        XCTAssertEqual(info, TTSInfo(provider: "edge", available: true))
        XCTAssertEqual(StubURLProtocol.lastRequest?.url?.absoluteString, "https://h/app/tts/info")
        XCTAssertEqual(StubURLProtocol.lastRequest?.timeoutInterval, APIClient.ttsInfoTimeout, "설정 줄이 오래 비지 않게 짧게")
        XCTAssertLessThanOrEqual(APIClient.ttsInfoTimeout, 5)
        StubURLProtocol.handler = { _ in (200, Data(#"{"provider":null,"available":false}"#.utf8)) }
        let missing = try await client.ttsInfo()
        XCTAssertEqual(missing, TTSInfo(provider: nil, available: false))
    }

    func testTTSSettingsGetAndPut() async throws {
        StubURLProtocol.handler = { _ in (200, Data(#"{"engine":"heygen","voice":"nadine"}"#.utf8)) }
        let current = try await client.ttsSettings()
        XCTAssertEqual(current, TTSSettings(engine: .heygen, voice: "nadine"))
        XCTAssertEqual(StubURLProtocol.lastRequest?.httpMethod, "GET")
        XCTAssertEqual(StubURLProtocol.lastRequest?.url?.absoluteString, "https://h/app/tts/settings")

        StubURLProtocol.handler = { _ in (200, Data(#"{"engine":"hermes","voice":"bram"}"#.utf8)) }
        let saved = try await client.setTTSSettings(TTSSettings(engine: .hermes, voice: "bram"))
        XCTAssertEqual(saved, TTSSettings(engine: .hermes, voice: "bram"))
        XCTAssertEqual(StubURLProtocol.lastRequest?.httpMethod, "PUT")
        XCTAssertEqual(StubURLProtocol.lastRequest?.url?.absoluteString, "https://h/app/tts/settings")
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(StubURLProtocol.lastBody)) as? [String: String])
        XCTAssertEqual(body, ["engine": "hermes", "voice": "bram"])

        StubURLProtocol.handler = { _ in (400, Data(#"{"error":"unknown voice"}"#.utf8)) }
        do {
            _ = try await client.setTTSSettings(TTSSettings(engine: .heygen, voice: "x"))
            XCTFail("400은 던진다")
        } catch {
            XCTAssertEqual(error as? APIError, .badRequest("unknown voice"))
        }
    }

    func testRegisterDeviceAndUpdateSettingsBodies() async throws {
        StubURLProtocol.handler = { _ in (200, Data(#"{"ok":true}"#.utf8)) }
        try await client.registerDevice(token: "00ab", environment: "sandbox", settings: PushSettings(jobs: .failures, preview: false))
        XCTAssertEqual(StubURLProtocol.lastRequest?.httpMethod, "POST")
        XCTAssertEqual(StubURLProtocol.lastRequest?.url?.absoluteString, "https://h/app/devices")
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(StubURLProtocol.lastBody)) as? [String: Any])
        XCTAssertEqual(body["token"] as? String, "00ab")
        XCTAssertEqual(body["environment"] as? String, "sandbox")
        let sent = try XCTUnwrap(body["settings"] as? [String: Any])
        XCTAssertEqual(sent["replies"] as? Bool, true)
        XCTAssertEqual(sent["inbox"] as? Bool, true)
        XCTAssertEqual(sent["jobs"] as? String, "failures")
        XCTAssertEqual(sent["preview"] as? Bool, false)
        XCTAssertEqual(sent["badge"] as? Bool, true)

        try await client.updateDeviceSettings(token: "00ab", settings: PushSettings(replies: false, jobs: .off))
        XCTAssertEqual(StubURLProtocol.lastRequest?.httpMethod, "PUT")
        XCTAssertEqual(StubURLProtocol.lastRequest?.url?.absoluteString, "https://h/app/devices/00ab/settings")
        let put = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(StubURLProtocol.lastBody)) as? [String: Any])
        XCTAssertEqual(put["replies"] as? Bool, false)
        XCTAssertEqual(put["jobs"] as? String, "off")
        XCTAssertNil(put["token"])

        try await client.deleteDevice(token: "00ab")
        XCTAssertEqual(StubURLProtocol.lastRequest?.httpMethod, "DELETE")
        XCTAssertEqual(StubURLProtocol.lastRequest?.url?.absoluteString, "https://h/app/devices/00ab")

        StubURLProtocol.handler = { _ in (404, Data(#"{"error":"not found"}"#.utf8)) }
        do {
            try await client.updateDeviceSettings(token: "zz", settings: .default)
            XCTFail("404는 던진다")
        } catch {
            XCTAssertEqual(error as? APIError, .notFound)
        }
    }

    func testCallMarkerPostsEventCallIdAndDuration() async throws {
        let json = #"{"message":{"id":"m7","chat_id":"c_9","role":"system","content":"음성 통화 · 1분 5초","status":"final","created_at":"a","updated_at":"a","client_msg_id":"call_k_end"}}"#
        StubURLProtocol.handler = { _ in (201, Data(json.utf8)) }
        let marker = try await client.callMarker(chatId: "c_9", event: "end", callId: "k", durationS: 65)
        XCTAssertEqual(marker.content, "음성 통화 · 1분 5초")
        let req = try XCTUnwrap(StubURLProtocol.lastRequest)
        XCTAssertEqual(req.httpMethod, "POST")
        XCTAssertEqual(req.url?.absoluteString, "https://h/app/conversations/c_9/call")
        var body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(StubURLProtocol.lastBody)) as? [String: Any])
        XCTAssertEqual(body["event"] as? String, "end")
        XCTAssertEqual(body["call_id"] as? String, "k")
        XCTAssertEqual(body["duration_s"] as? Int, 65)
        _ = try await client.callMarker(chatId: "c_9", event: "start", callId: "k", durationS: nil)
        body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(StubURLProtocol.lastBody)) as? [String: Any])
        XCTAssertEqual(body["event"] as? String, "start")
        XCTAssertNil(body["duration_s"], "시작은 시간을 보내지 않는다")
    }

    func testProfileAvatarSendsIfNoneMatchAndReadsETag() async throws {
        StubURLProtocol.handler = { _ in (200, Data([9, 9])) }
        StubURLProtocol.responseHeaders = ["ETag": "\"abc123\""]
        let first = try await client.profileAvatar(name: "ops", etag: nil)
        XCTAssertEqual(first, .image(Data([9, 9]), etag: "abc123"))
        let req = try XCTUnwrap(StubURLProtocol.lastRequest)
        XCTAssertEqual(req.url?.absoluteString, "https://h/app/profiles/ops/avatar")
        XCTAssertEqual(req.value(forHTTPHeaderField: "Authorization"), "Bearer t")
        XCTAssertNil(req.value(forHTTPHeaderField: "If-None-Match"))

        StubURLProtocol.handler = { _ in (304, Data()) }
        let second = try await client.profileAvatar(name: "ops", etag: "abc123")
        XCTAssertEqual(second, .notModified)
        XCTAssertEqual(StubURLProtocol.lastRequest?.value(forHTTPHeaderField: "If-None-Match"), "\"abc123\"")

        StubURLProtocol.handler = { _ in (404, Data(#"{"error":"not found"}"#.utf8)) }
        do { _ = try await client.profileAvatar(name: "ops", etag: nil); XCTFail("404") } catch {
            XCTAssertEqual(error as? APIError, .notFound)
        }
    }

    func testUnquotedETag() {
        XCTAssertEqual(APIClient.unquotedETag("\"abc\""), "abc")
        XCTAssertEqual(APIClient.unquotedETag("W/\"abc\""), "abc")
        XCTAssertEqual(APIClient.unquotedETag("abc"), "abc")
    }

    func testUndoRoutePostsToRouteUndo() async throws {
        let json = """
        {"chat_id":"c_n","routed":"new","message":{"id":"m1","chat_id":"c_n","role":"user","content":"hi",\
        "status":"final","created_at":"a","updated_at":"b","client_msg_id":"k2"}}
        """
        StubURLProtocol.handler = { _ in (202, Data(json.utf8)) }
        let resp = try await client.undoRoute(messageId: "m1", clientMsgId: "k2")
        XCTAssertEqual(resp.chatId, "c_n")
        XCTAssertEqual(StubURLProtocol.lastRequest?.url?.absoluteString, "https://h/app/route/undo")
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(StubURLProtocol.lastBody)) as? [String: Any])
        XCTAssertEqual(body["message_id"] as? String, "m1")
        XCTAssertEqual(body["client_msg_id"] as? String, "k2")
    }

    func testMaps401ToUnauthorized() async {
        StubURLProtocol.handler = { _ in (401, Data(#"{"error":"unauthorized"}"#.utf8)) }
        do {
            _ = try await client.conversations()
            XCTFail("expected throw")
        } catch {
            XCTAssertEqual(error as? APIError, .unauthorized)
        }
    }

    func testMapsNetworkErrorToUnreachable() async {
        StubURLProtocol.handler = { _ in throw URLError(.notConnectedToInternet) }
        do {
            _ = try await client.health()
            XCTFail("expected throw")
        } catch {
            XCTAssertEqual(error as? APIError, .unreachable)
        }
    }

    /// 취소된 요청은 서버에 닿지 않은 것(unreachable)이 아니다: 취소로 알린다.
    func testCancelledRequestRethrowsCancellation() async {
        StubURLProtocol.handler = { _ in throw URLError(.cancelled) }
        do {
            _ = try await client.conversations()
            XCTFail("expected throw")
        } catch {
            XCTAssertTrue(error is CancellationError, "got \(error)")
        }
    }

    /// 실제 클라이언트로: 취소된 읽기는 ChatStore의 연결 상태를 오프라인으로 바꾸지 않는다.
    @MainActor
    func testCancelledRequestLeavesChatStoreConnectionUnchanged() async {
        let store = ChatStore(api: client)
        let before = store.connection
        StubURLProtocol.handler = { _ in throw URLError(.cancelled) }
        await store.refresh()
        XCTAssertEqual(store.connection, before)
        let opened = await store.open("c_1")
        XCTAssertFalse(opened)
        XCTAssertEqual(store.connection, before)
        // 진짜 네트워크 실패는 여전히 오프라인이다.
        StubURLProtocol.handler = { _ in throw URLError(.notConnectedToInternet) }
        await store.refresh()
        XCTAssertEqual(store.connection, .offline)
    }

    func testWebSocketRequestSendsBearerHeaderNotQueryToken() async throws {
        let req = try await client.webSocketRequest()
        XCTAssertEqual(req.url?.absoluteString, "wss://h/app/ws")
        XCTAssertNil(req.url?.query)
        XCTAssertEqual(req.value(forHTTPHeaderField: "Authorization"), "Bearer t")
    }

    func testRejectsNonHTTPServerURLWithoutCrashing() async {
        XCTAssertNil(AppSettings.validatedServerURL("ftp://h/app"))
        XCTAssertNil(AppSettings.validatedServerURL("not a url"))
        XCTAssertEqual(AppSettings.validatedServerURL(" https://h/app ")?.absoluteString, "https://h/app")
        settings.serverURL = URL(string: "ftp://h/app")!
        do {
            _ = try await client.conversations()
            XCTFail("expected throw")
        } catch {
            XCTAssertEqual(error as? APIError, .unreachable)
        }
        do {
            _ = try await client.webSocketRequest()
            XCTFail("expected throw")
        } catch {
            XCTAssertEqual(error as? APIError, .unreachable)
        }
    }
}

final class GroupAPITests: XCTestCase {
    private var suite: String!
    private var keychain: Keychain!
    private var client: APIClient!
    private let group = #"{"chat_id":"g_1","created_at":"a","last_active_at":"b","archived":0,"kind":"group","group":{"facilitator":"default","members":["dev"],"plan_confirm":false,"request_state":"idle"}}"#

    override func setUpWithError() throws {
        suite = "hermes.tests.\(UUID().uuidString)"
        keychain = Keychain(service: suite)
        let settings = AppSettings(defaults: UserDefaults(suiteName: suite)!, keychain: keychain)
        settings.serverURL = URL(string: "https://h/app")!
        try settings.saveToken("t")
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [StubURLProtocol.self]
        client = APIClient(settings: settings, session: URLSession(configuration: cfg))
        StubURLProtocol.lastBody = nil
    }

    override func tearDown() {
        try? keychain.set("", for: "token")
        UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
    }

    private func body() -> [String: Any] {
        (try? JSONSerialization.jsonObject(with: StubURLProtocol.lastBody ?? Data()) as? [String: Any]) ?? [:]
    }

    func testCreateGroupPathAndBody() async throws {
        let json = group
        StubURLProtocol.handler = { _ in (201, Data(json.utf8)) }
        let c = try await client.createGroup(title: "팀", facilitator: "default", members: ["dev"], planConfirm: true)
        XCTAssertEqual(StubURLProtocol.lastRequest?.httpMethod, "POST")
        XCTAssertEqual(StubURLProtocol.lastRequest?.url?.path, "/app/groups")
        let b = body()
        XCTAssertEqual(b["title"] as? String, "팀")
        XCTAssertEqual(b["facilitator"] as? String, "default")
        XCTAssertEqual(b["members"] as? [String], ["dev"])
        XCTAssertEqual(b["plan_confirm"] as? Bool, true)
        XCTAssertTrue(c.isGroup)
    }

    func testUpdateGroupSendsOnlyGivenFieldsAndMapsConflict() async throws {
        let json = group
        StubURLProtocol.handler = { _ in (200, Data(json.utf8)) }
        _ = try await client.updateGroup(chatId: "g_1", title: nil, facilitator: nil, members: ["dev", "ops"], planConfirm: nil)
        XCTAssertEqual(StubURLProtocol.lastRequest?.httpMethod, "PATCH")
        XCTAssertEqual(StubURLProtocol.lastRequest?.url?.path, "/app/groups/g_1")
        XCTAssertEqual(Set(body().keys), ["members"])
        StubURLProtocol.handler = { _ in (409, Data(#"{"error":"request running"}"#.utf8)) }
        do { _ = try await client.updateGroup(chatId: "g_1", title: nil, facilitator: nil, members: ["x"], planConfirm: nil); XCTFail() }
        catch { XCTAssertEqual(error as? APIError, .conflict(nil)) }
        StubURLProtocol.handler = { _ in (400, Data(#"{"error":"profile not eligible: x"}"#.utf8)) }
        do { _ = try await client.updateGroup(chatId: "g_1", title: nil, facilitator: nil, members: ["x"], planConfirm: nil); XCTFail() }
        catch { XCTAssertEqual(error as? APIError, .badRequest("profile not eligible: x")) }
    }

    func testGroupGet() async throws {
        let json = group
        StubURLProtocol.handler = { _ in (200, Data(json.utf8)) }
        let c = try await client.group(chatId: "g_1")
        XCTAssertEqual(StubURLProtocol.lastRequest?.httpMethod, "GET")
        XCTAssertEqual(StubURLProtocol.lastRequest?.url?.path, "/app/groups/g_1")
        XCTAssertEqual(c.group?.members, ["dev"])
    }
}
