#if canImport(XCTest)
import XCTest
import Foundation
@testable import MeMeetCore

/// Thread-safe URLProtocol stub to capture real HTTP requests made by `LLMService`
/// and return deterministic provider JSON responses.
private final class MockLLMURLProtocol: URLProtocol, @unchecked Sendable {
    struct RecordedRequest: @unchecked Sendable {
        let url: URL
        let headers: [String: String]
        let bodyJSON: [String: Any]
    }

    private static let lock = NSLock()
    private static var _recorded: [RecordedRequest] = []
    private static var _handler: ((URLRequest, [String: Any]) throws -> (Int, Data))?

    static func reset(handler: @escaping (URLRequest, [String: Any]) throws -> (Int, Data)) {
        lock.lock()
        defer { lock.unlock() }
        _recorded = []
        _handler = handler
    }

    static var recorded: [RecordedRequest] {
        lock.lock()
        defer { lock.unlock() }
        return _recorded
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        var bodyData = request.httpBody
        if bodyData == nil, let stream = request.httpBodyStream {
            stream.open()
            var data = Data()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let read = stream.read(&buffer, maxLength: buffer.count)
                if read > 0 { data.append(buffer, count: read) } else { break }
            }
            stream.close()
            bodyData = data
        }

        let json = (bodyData.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }) ?? [:]
        let headers = request.allHTTPHeaderFields ?? [:]

        Self.lock.lock()
        if let url = request.url {
            Self._recorded.append(RecordedRequest(url: url, headers: headers, bodyJSON: json))
        }
        let handler = Self._handler
        Self.lock.unlock()

        do {
            let (status, responseData) = try handler?(request, json) ?? (200, Data())
            let http = HTTPURLResponse(
                url: request.url ?? URL(string: "https://mock.local")!,
                statusCode: status,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            )!
            client?.urlProtocol(self, didReceive: http, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: responseData)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

final class MeetingChatPromptCacheTests: XCTestCase {
    private func makeMockedService() -> LLMService {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [MockLLMURLProtocol.self]
        return LLMService(session: URLSession(configuration: cfg))
    }

    private func makeSegments(count: Int, meetingId: Int64 = 42) -> [MeetingSegment] {
        var result: [MeetingSegment] = []
        result.reserveCapacity(count)
        for i in 0..<count {
            let isMe = (i % 2 == 0)
            let channel: MeetingChannel = isMe ? .me : .remote
            let label = isMe ? "Me" : "Alex"
            let start = Double(i * 12)
            let seg = MeetingSegment(
                id: Int64(i + 1),
                meetingId: meetingId,
                channel: channel,
                speakerLabel: label,
                startSec: start,
                endSec: start + 10.0,
                rawText: "Segment \(i): discussing prompt caching architecture, latency budgets, and release milestones."
            )
            result.append(seg)
        }
        return result
    }

    private func makeAlternatingHistory(count: Int, meetingId: Int64 = 42, threadId: Int64 = 1) -> [MeetingChatMessage] {
        var result: [MeetingChatMessage] = []
        result.reserveCapacity(count)
        for i in 0..<count {
            let isUser = (i % 2 == 0)
            let role: MeetingChatRole = isUser ? .user : .assistant
            let text = isUser ? "Question #\(i)" : "Answer #\(i)"
            let msg = MeetingChatMessage(
                id: Int64(i + 1),
                meetingId: meetingId,
                threadId: threadId,
                role: role,
                text: text
            )
            result.append(msg)
        }
        return result
    }

    // MARK: - 1. System Prompt Block Ordering & Edit Resilience

    func testSystemBlocksPutTranscriptBeforeMutableMetadata() {
        let segments = makeSegments(count: 15)

        let blocksInitial = LLMService.buildMeetingChatSystemBlocks(
            title: "Weekly Sync",
            contextHint: "Alex, Me",
            summaryMarkdown: "",
            segments: segments,
            isLiveRecording: false
        )
        let blocksAfterSummaryAndRename = LLMService.buildMeetingChatSystemBlocks(
            title: "Q4 Architecture Review (Renamed)",
            contextHint: "Alex, Sam, Me",
            summaryMarkdown: "We decided to ship prompt caching across all providers.",
            segments: segments,
            isLiveRecording: false
        )

        XCTAssertEqual(blocksInitial.count, 2)
        XCTAssertEqual(blocksAfterSummaryAndRename.count, 2)

        // Block 1 (instructions + full transcript) must be cacheable and 100% byte-identical even after Title/Summary edits
        XCTAssertTrue(blocksInitial[0].cacheable)
        XCTAssertTrue(blocksAfterSummaryAndRename[0].cacheable)
        XCTAssertEqual(blocksInitial[0].text, blocksAfterSummaryAndRename[0].text)
        XCTAssertTrue(blocksInitial[0].text.contains("Segment 0:"))
        XCTAssertTrue(blocksInitial[0].text.contains("Segment 14:"))
        XCTAssertFalse(blocksInitial[0].text.contains("Weekly Sync"))

        // Block 2 holds mutable metadata & summary and is also cacheable for completed meetings
        XCTAssertTrue(blocksInitial[1].cacheable)
        XCTAssertTrue(blocksAfterSummaryAndRename[1].cacheable)
        XCTAssertTrue(blocksAfterSummaryAndRename[1].text.contains("Q4 Architecture Review (Renamed)"))
        XCTAssertTrue(blocksAfterSummaryAndRename[1].text.contains("We decided to ship prompt caching"))
    }

    // MARK: - 2. Live Recording Chunking Stability

    func testLiveRecordingChunksTranscriptIntoStablePrefixAndVolatileTail() {
        let segs30 = makeSegments(count: 30)
        let segs42 = makeSegments(count: 42)
        let segs50 = makeSegments(count: 50)

        let live30 = LLMService.buildMeetingChatSystemBlocks(
            title: "Live Call",
            contextHint: "",
            summaryMarkdown: "",
            segments: segs30,
            isLiveRecording: true,
            liveChunkSize: 25
        )
        let live42 = LLMService.buildMeetingChatSystemBlocks(
            title: "Live Call",
            contextHint: "",
            summaryMarkdown: "",
            segments: segs42,
            isLiveRecording: true,
            liveChunkSize: 25
        )
        let live50 = LLMService.buildMeetingChatSystemBlocks(
            title: "Live Call",
            contextHint: "",
            summaryMarkdown: "",
            segments: segs50,
            isLiveRecording: true,
            liveChunkSize: 25
        )
        let completed50 = LLMService.buildMeetingChatSystemBlocks(
            title: "Live Call",
            contextHint: "",
            summaryMarkdown: "",
            segments: segs50,
            isLiveRecording: false,
            liveChunkSize: 25
        )

        // While live segments grow from 30 -> 42, Block 1 stays locked to 0..<25 (100% cache hit!)
        XCTAssertEqual(live30[0].text, live42[0].text)
        XCTAssertTrue(live30[0].cacheable)
        XCTAssertTrue(live30[0].text.contains("Segment 24:"))
        XCTAssertFalse(live30[0].text.contains("Segment 25:"))

        // Volatile live tail sits in Block 2 (joined with "\n") and metadata sits in Block 3, both non-cacheable while growing
        XCTAssertEqual(live30.count, 3)
        XCTAssertEqual(live42.count, 3)
        XCTAssertFalse(live30[1].cacheable)
        XCTAssertFalse(live42[1].cacheable)
        XCTAssertEqual(live42[1].joinSeparator, "\n")
        XCTAssertTrue(live42[1].text.contains("Segment 41:"))
        XCTAssertFalse(live42[2].cacheable)
        XCTAssertTrue(live42[2].text.contains("MEETING METADATA"))

        // Flattened string for flat-prefix providers (OpenAI/Ollama) is 100% continuous across chunk rollovers and completion!
        let flatLive42 = SystemPromptBlock.flatten(live42)
        let flatLive50 = SystemPromptBlock.flatten(live50)
        let flatCompleted50 = SystemPromptBlock.flatten(completed50)
        XCTAssertEqual(flatLive50, flatCompleted50)
        XCTAssertTrue(flatLive50.hasPrefix(String(flatLive42.prefix(flatLive42.range(of: "\n\n=== MEETING METADATA ===" )!.lowerBound.utf16Offset(in: flatLive42)))))

        // At an exact chunk boundary (50), live and completed Block 1 match identically
        XCTAssertEqual(live50[0].text, completed50[0].text)
        XCTAssertTrue(live50[1].cacheable)
    }

    // MARK: - 3. Batch History Windowing & Turn Sanitization

    func testPrepareChatTurnsUsesBatchTrimmingInsteadOfSlidingWindow() {
        // Turns 1..40: no eviction, prefix stays pinned at Question #0
        let turns39 = LLMService.prepareChatTurns(history: makeAlternatingHistory(count: 39), maxTurns: 40, trimBatch: 16)
        let turns40 = LLMService.prepareChatTurns(history: makeAlternatingHistory(count: 40), maxTurns: 40, trimBatch: 16)
        XCTAssertEqual(turns39.count, 39)
        XCTAssertEqual(turns40.count, 40)
        XCTAssertEqual(turns39.first?.content, "Question #0")
        XCTAssertEqual(turns40.first?.content, "Question #0")

        // Turns 41..56: batch drops first 16 messages ONCE and locks start at Question #16 for 16 turns!
        let turns41 = LLMService.prepareChatTurns(history: makeAlternatingHistory(count: 41), maxTurns: 40, trimBatch: 16)
        let turns42 = LLMService.prepareChatTurns(history: makeAlternatingHistory(count: 42), maxTurns: 40, trimBatch: 16)
        let turns56 = LLMService.prepareChatTurns(history: makeAlternatingHistory(count: 56), maxTurns: 40, trimBatch: 16)

        XCTAssertEqual(turns41.first?.content, "Question #16")
        XCTAssertEqual(turns42.first?.content, "Question #16")
        XCTAssertEqual(turns56.first?.content, "Question #16")
        XCTAssertEqual(turns41.count, 25)
        XCTAssertEqual(turns56.count, 40)

        // Exact prefix match between turns41 and turns56!
        XCTAssertEqual(
            turns41.map { "\($0.role):\($0.content)" },
            Array(turns56.prefix(turns41.count)).map { "\($0.role):\($0.content)" }
        )

        // Turn 57 rolls forward by another batch of 16 -> Question #32
        let turns57 = LLMService.prepareChatTurns(history: makeAlternatingHistory(count: 57), maxTurns: 40, trimBatch: 16)
        XCTAssertEqual(turns57.first?.content, "Question #32")
        XCTAssertEqual(turns57.first?.role, "user")
    }

    func testPrepareChatTurnsSanitizesConsecutiveRolesAndLeadingAssistant() {
        let messy: [MeetingChatMessage] = [
            MeetingChatMessage(meetingId: 1, threadId: 1, role: .assistant, text: "Orphan assistant"),
            MeetingChatMessage(meetingId: 1, threadId: 1, role: .user, text: "   "),
            MeetingChatMessage(meetingId: 1, threadId: 1, role: .user, text: "First question (timed out)"),
            MeetingChatMessage(meetingId: 1, threadId: 1, role: .user, text: "Retry question"),
            MeetingChatMessage(meetingId: 1, threadId: 1, role: .assistant, text: "Got it"),
            MeetingChatMessage(meetingId: 1, threadId: 1, role: .user, text: "Follow-up")
        ]

        let turns = LLMService.prepareChatTurns(history: messy)
        XCTAssertEqual(turns.count, 3)
        XCTAssertEqual(turns[0].role, "user")
        XCTAssertEqual(turns[0].content, "First question (timed out)\n\nRetry question")
        XCTAssertEqual(turns[1].role, "assistant")
        XCTAssertEqual(turns[1].content, "Got it")
        XCTAssertEqual(turns[2].role, "user")
        XCTAssertEqual(turns[2].content, "Follow-up")
    }

    // MARK: - 4. Anthropic Direct End-to-End Caching & Multi-Thread Reuse

    func testAnthropicDirectPayloadBreakpointsMultiThreadReuseAndUsageNormalization() async throws {
        let service = makeMockedService()
        let segments = makeSegments(count: 20, meetingId: 42)
        let cfg = LLMConfiguration(
            dictationMode: .off,
            meetingSummaryMode: .cloudHybrid,
            cloudProvider: .anthropic,
            cloudBaseURL: "https://api.anthropic.com/v1",
            cloudModel: "claude-sonnet-4-20250514"
        )

        var callIndex = 0
        MockLLMURLProtocol.reset { _, _ in
            callIndex += 1
            if callIndex == 1 {
                // Turn 1: cache write
                let body = """
                {
                  "content": [{"type": "text", "text": "Action items: ship caching."}],
                  "usage": {
                    "input_tokens": 50,
                    "cache_creation_input_tokens": 12000,
                    "cache_read_input_tokens": 0,
                    "output_tokens": 120
                  }
                }
                """
                return (200, Data(body.utf8))
            } else {
                // Turn 2 & Thread 2 Turn 1: cache read!
                let body = """
                {
                  "content": [{"type": "text", "text": "Confirmed from transcript."}],
                  "usage": {
                    "input_tokens": 80,
                    "cache_creation_input_tokens": 120,
                    "cache_read_input_tokens": 12000,
                    "output_tokens": 90
                  }
                }
                """
                return (200, Data(body.utf8))
            }
        }

        // Thread 1, Turn 1
        let t1m1 = MeetingChatMessage(id: 1, meetingId: 42, threadId: 101, role: .user, text: "What are the action items?")
        let res1 = try await service.chatAboutMeetingWithUsage(
            meetingId: 42,
            title: "Arch Sync",
            contextHint: "Alex",
            summaryMarkdown: "Short summary",
            segments: segments,
            history: [t1m1],
            config: cfg,
            apiKey: "sk-ant-test"
        )
        XCTAssertEqual(res1.text, "Action items: ship caching.")
        XCTAssertEqual(res1.usage?.inputTokens, 12_050)
        XCTAssertEqual(res1.usage?.cacheWriteTokens, 12_000)
        XCTAssertEqual(res1.usage?.cachedInputTokens, 0)

        // Thread 1, Turn 2
        let t1a1 = MeetingChatMessage(id: 2, meetingId: 42, threadId: 101, role: .assistant, text: res1.text)
        let t1m2 = MeetingChatMessage(id: 3, meetingId: 42, threadId: 101, role: .user, text: "Who owns the first item?")
        let res2 = try await service.chatAboutMeetingWithUsage(
            meetingId: 42,
            title: "Arch Sync",
            contextHint: "Alex",
            summaryMarkdown: "Short summary",
            segments: segments,
            history: [t1m1, t1a1, t1m2],
            config: cfg,
            apiKey: "sk-ant-test"
        )
        XCTAssertEqual(res2.usage?.inputTokens, 12_200)
        XCTAssertEqual(res2.usage?.cachedInputTokens, 12_000)
        XCTAssertEqual(res2.usage?.cacheWriteTokens, 120)
        XCTAssertGreaterThan(res2.usage?.cacheHitRatio ?? 0, 0.98)

        // Thread 2 (brand new chat on SAME meeting), Turn 1
        let t2m1 = MeetingChatMessage(id: 4, meetingId: 42, threadId: 102, role: .user, text: "Did Alex mention latency?")
        _ = try await service.chatAboutMeetingWithUsage(
            meetingId: 42,
            title: "Arch Sync",
            contextHint: "Alex",
            summaryMarkdown: "Short summary",
            segments: segments,
            history: [t2m1],
            config: cfg,
            apiKey: "sk-ant-test"
        )

        let recorded = MockLLMURLProtocol.recorded
        XCTAssertEqual(recorded.count, 3)

        // Verify headers
        XCTAssertEqual(recorded[0].headers["x-api-key"], "sk-ant-test")
        XCTAssertEqual(recorded[0].headers["anthropic-version"], "2023-06-01")

        // Verify system blocks have explicit cache_control and are 100% identical across Thread 1 and Thread 2
        let sys1 = try XCTUnwrap(recorded[0].bodyJSON["system"] as? [[String: Any]])
        let sys2 = try XCTUnwrap(recorded[1].bodyJSON["system"] as? [[String: Any]])
        let sysThread2 = try XCTUnwrap(recorded[2].bodyJSON["system"] as? [[String: Any]])

        XCTAssertEqual(sys1.count, 2)
        XCTAssertEqual((sys1[0]["cache_control"] as? [String: String])?["type"], "ephemeral")
        XCTAssertEqual((sys1[1]["cache_control"] as? [String: String])?["type"], "ephemeral")
        XCTAssertEqual(sys1[0]["text"] as? String, sys2[0]["text"] as? String)
        XCTAssertEqual(sys1[0]["text"] as? String, sysThread2[0]["text"] as? String)
        XCTAssertEqual(sys1[1]["text"] as? String, sysThread2[1]["text"] as? String)

        // Verify Turn 2 places cache_control ONLY on the last message (total breakpoints = 3 <= 4)
        let msgs2 = try XCTUnwrap(recorded[1].bodyJSON["messages"] as? [[String: Any]])
        XCTAssertEqual(msgs2.count, 3)
        XCTAssertEqual(msgs2[0]["content"] as? String, "What are the action items?")
        XCTAssertEqual(msgs2[1]["content"] as? String, "Action items: ship caching.")
        let lastContent = try XCTUnwrap(msgs2[2]["content"] as? [[String: Any]])
        XCTAssertEqual(lastContent.count, 1)
        XCTAssertEqual(lastContent[0]["text"] as? String, "Who owns the first item?")
        XCTAssertEqual((lastContent[0]["cache_control"] as? [String: String])?["type"], "ephemeral")
    }

    // MARK: - 5. OpenRouter Multi-Model Routing & Cache Control

    func testOpenRouterExplicitCacheControlAndSessionAffinityAcrossModels() async throws {
        let service = makeMockedService()
        let segments = makeSegments(count: 10, meetingId: 99)
        let history = [MeetingChatMessage(id: 1, meetingId: 99, threadId: 1, role: .user, text: "Summarize decisions")]

        MockLLMURLProtocol.reset { _, _ in
            let body = """
            {
              "choices": [{"finish_reason": "stop", "message": {"content": "Decision 1"}}],
              "usage": {
                "prompt_tokens": 8000,
                "completion_tokens": 45,
                "prompt_tokens_details": {
                  "cached_tokens": 7400,
                  "cache_write_tokens": 200
                }
              }
            }
            """
            return (200, Data(body.utf8))
        }

        let models = [
            "anthropic/claude-sonnet-4",
            "google/gemini-2.5-flash",
            "openai/gpt-4o-mini",
            "deepseek/deepseek-chat"
        ]

        for model in models {
            let cfg = LLMConfiguration(
                dictationMode: .off,
                meetingSummaryMode: .cloudHybrid,
                cloudProvider: .openAICompatible,
                cloudBaseURL: "https://openrouter.ai/api/v1",
                cloudModel: model
            )
            let res = try await service.chatAboutMeetingWithUsage(
                meetingId: 99,
                title: "OpenRouter Test",
                contextHint: "",
                summaryMarkdown: "Brief",
                segments: segments,
                history: history,
                config: cfg,
                apiKey: "sk-or-test"
            )
            XCTAssertEqual(res.text, "Decision 1")
            XCTAssertEqual(res.usage?.inputTokens, 8_000)
            XCTAssertEqual(res.usage?.cachedInputTokens, 7_400)
            XCTAssertEqual(res.usage?.cacheWriteTokens, 200)
        }

        let recorded = MockLLMURLProtocol.recorded
        XCTAssertEqual(recorded.count, 4)

        // 0: anthropic/claude-sonnet-4 -> explicit multipart cache_control + session_id, no prompt_cache_key
        let claudeBody = recorded[0].bodyJSON
        XCTAssertEqual(claudeBody["session_id"] as? String, "memeet-meeting-99")
        XCTAssertNil(claudeBody["prompt_cache_key"])
        let claudeMsgs = try XCTUnwrap(claudeBody["messages"] as? [[String: Any]])
        let claudeSysParts = try XCTUnwrap(claudeMsgs[0]["content"] as? [[String: Any]])
        XCTAssertEqual(claudeSysParts.count, 2)
        XCTAssertEqual((claudeSysParts[0]["cache_control"] as? [String: String])?["type"], "ephemeral")
        XCTAssertEqual((claudeSysParts[1]["cache_control"] as? [String: String])?["type"], "ephemeral")
        let claudeUserParts = try XCTUnwrap(claudeMsgs[1]["content"] as? [[String: Any]])
        XCTAssertEqual((claudeUserParts[0]["cache_control"] as? [String: String])?["type"], "ephemeral")

        // 1: google/gemini-2.5-flash -> explicit cache_control ONLY on system (not last user message!) + session_id
        let geminiBody = recorded[1].bodyJSON
        XCTAssertEqual(geminiBody["session_id"] as? String, "memeet-meeting-99")
        let geminiMsgs = try XCTUnwrap(geminiBody["messages"] as? [[String: Any]])
        let geminiSysParts = try XCTUnwrap(geminiMsgs[0]["content"] as? [[String: Any]])
        XCTAssertEqual((geminiSysParts[0]["cache_control"] as? [String: String])?["type"], "ephemeral")
        XCTAssertEqual((geminiSysParts[1]["cache_control"] as? [String: String])?["type"], "ephemeral")
        // Critical: Gemini on OpenRouter only honors the LAST cache_control breakpoint, so user turn must stay plain string
        XCTAssertNotNil(geminiMsgs[1]["content"] as? String)

        // 2: openai/gpt-4o-mini -> plain string messages + session_id + prompt_cache_key
        let openaiBody = recorded[2].bodyJSON
        XCTAssertEqual(openaiBody["session_id"] as? String, "memeet-meeting-99")
        XCTAssertEqual(openaiBody["prompt_cache_key"] as? String, "memeet-meeting-99")
        let openaiMsgs = try XCTUnwrap(openaiBody["messages"] as? [[String: Any]])
        XCTAssertNotNil(openaiMsgs[0]["content"] as? String)
        XCTAssertNotNil(openaiMsgs[1]["content"] as? String)

        // 3: deepseek/deepseek-chat -> plain string messages + session_id, no prompt_cache_key
        let deepseekBody = recorded[3].bodyJSON
        XCTAssertEqual(deepseekBody["session_id"] as? String, "memeet-meeting-99")
        XCTAssertNil(deepseekBody["prompt_cache_key"])
        let deepseekMsgs = try XCTUnwrap(deepseekBody["messages"] as? [[String: Any]])
        XCTAssertNotNil(deepseekMsgs[0]["content"] as? String)
    }

    // MARK: - 6. OpenAI Direct `prompt_cache_key` & Cross-Thread Reuse

    func testOpenAIDirectPromptCacheKeyAndCrossThreadPrefixStability() async throws {
        let service = makeMockedService()
        let segments = makeSegments(count: 15, meetingId: 77)
        let cfg = LLMConfiguration(
            dictationMode: .off,
            meetingSummaryMode: .cloudHybrid,
            cloudProvider: .openAICompatible,
            cloudBaseURL: "https://api.openai.com/v1",
            cloudModel: "gpt-4o-mini"
        )

        MockLLMURLProtocol.reset { _, _ in
            let body = """
            {
              "choices": [{"finish_reason": "stop", "message": {"content": "Answer"}}],
              "usage": {
                "prompt_tokens": 5000,
                "completion_tokens": 60,
                "prompt_tokens_details": {"cached_tokens": 4608}
              }
            }
            """
            return (200, Data(body.utf8))
        }

        // Thread 1
        let res1 = try await service.chatAboutMeetingWithUsage(
            meetingId: 77,
            title: "Roadmap",
            contextHint: "",
            summaryMarkdown: "Summary",
            segments: segments,
            history: [MeetingChatMessage(id: 1, meetingId: 77, threadId: 1, role: .user, text: "Thread 1 Q1")],
            config: cfg,
            apiKey: "sk-openai-test"
        )
        // Thread 2 (same meeting)
        _ = try await service.chatAboutMeetingWithUsage(
            meetingId: 77,
            title: "Roadmap",
            contextHint: "",
            summaryMarkdown: "Summary",
            segments: segments,
            history: [MeetingChatMessage(id: 2, meetingId: 77, threadId: 2, role: .user, text: "Thread 2 Q1")],
            config: cfg,
            apiKey: "sk-openai-test"
        )

        XCTAssertEqual(res1.usage?.cachedInputTokens, 4608)

        let recorded = MockLLMURLProtocol.recorded
        XCTAssertEqual(recorded.count, 2)
        XCTAssertEqual(recorded[0].bodyJSON["prompt_cache_key"] as? String, "memeet-meeting-77")
        XCTAssertEqual(recorded[1].bodyJSON["prompt_cache_key"] as? String, "memeet-meeting-77")
        XCTAssertNil(recorded[0].bodyJSON["session_id"])

        let sys1 = ((recorded[0].bodyJSON["messages"] as? [[String: Any]])?.first)?["content"] as? String
        let sys2 = ((recorded[1].bodyJSON["messages"] as? [[String: Any]])?.first)?["content"] as? String
        XCTAssertNotNil(sys1)
        XCTAssertEqual(sys1, sys2)
    }

    // MARK: - 7. Offline Local LLM (Ollama / LM Studio / MLX) Compatibility

    func testOfflineLocalServerOmitsCloudCacheFieldsAndKeepsStablePrefix() async throws {
        let service = makeMockedService()
        let segments = makeSegments(count: 10, meetingId: 12)
        let cfg = LLMConfiguration(
            dictationMode: .off,
            meetingSummaryMode: .offlineLocal,
            localBaseURL: "http://127.0.0.1:11434/v1",
            localModel: "qwen2.5:7b"
        )

        MockLLMURLProtocol.reset { _, _ in
            let body = """
            {
              "choices": [{"finish_reason": "stop", "message": {"content": "Local answer"}}],
              "usage": {"prompt_tokens": 2400, "completion_tokens": 40}
            }
            """
            return (200, Data(body.utf8))
        }

        let res = try await service.chatAboutMeetingWithUsage(
            meetingId: 12,
            title: "Local Call",
            contextHint: "",
            summaryMarkdown: "",
            segments: segments,
            history: [MeetingChatMessage(id: 1, meetingId: 12, threadId: 1, role: .user, text: "Hi local")],
            config: cfg,
            apiKey: ""
        )
        XCTAssertEqual(res.text, "Local answer")
        XCTAssertEqual(res.usage?.inputTokens, 2400)
        XCTAssertEqual(res.usage?.cachedInputTokens, 0)

        let body = try XCTUnwrap(MockLLMURLProtocol.recorded.first?.bodyJSON)
        XCTAssertNil(body["prompt_cache_key"])
        XCTAssertNil(body["session_id"])
        let msgs = try XCTUnwrap(body["messages"] as? [[String: Any]])
        // Must be plain strings so strict local OpenAI-compatible servers never fail
        XCTAssertNotNil(msgs[0]["content"] as? String)
        XCTAssertNotNil(msgs[1]["content"] as? String)
    }

    // MARK: - 8. Google Gemini Direct Multi-Part System Instruction & Usage Parsing

    func testGeminiDirectMultiPartSystemInstructionAndCachedUsageParsing() async throws {
        let service = makeMockedService()
        let segments = makeSegments(count: 12, meetingId: 55)
        let cfg = LLMConfiguration(
            dictationMode: .off,
            meetingSummaryMode: .cloudHybrid,
            cloudProvider: .gemini,
            cloudBaseURL: "https://generativelanguage.googleapis.com/v1beta",
            cloudModel: "gemini-2.5-flash"
        )

        MockLLMURLProtocol.reset { _, _ in
            let body = """
            {
              "candidates": [{"content": {"parts": [{"text": "Gemini reply"}]}}],
              "usageMetadata": {
                "promptTokenCount": 6000,
                "cachedContentTokenCount": 5100,
                "candidatesTokenCount": 80
              }
            }
            """
            return (200, Data(body.utf8))
        }

        let history = [
            MeetingChatMessage(id: 1, meetingId: 55, threadId: 1, role: .user, text: "First Q"),
            MeetingChatMessage(id: 2, meetingId: 55, threadId: 1, role: .assistant, text: "First A"),
            MeetingChatMessage(id: 3, meetingId: 55, threadId: 1, role: .user, text: "Second Q")
        ]

        let res = try await service.chatAboutMeetingWithUsage(
            meetingId: 55,
            title: "Gemini Call",
            contextHint: "Notes",
            summaryMarkdown: "Summary",
            segments: segments,
            history: history,
            config: cfg,
            apiKey: "gm-test-key"
        )

        XCTAssertEqual(res.text, "Gemini reply")
        XCTAssertEqual(res.usage?.inputTokens, 6000)
        XCTAssertEqual(res.usage?.cachedInputTokens, 5100)
        XCTAssertEqual(res.usage?.outputTokens, 80)

        let req = try XCTUnwrap(MockLLMURLProtocol.recorded.first)
        XCTAssertEqual(req.headers["x-goog-api-key"], "gm-test-key")
        let sysInst = try XCTUnwrap(req.bodyJSON["system_instruction"] as? [String: Any])
        let parts = try XCTUnwrap(sysInst["parts"] as? [[String: String]])
        XCTAssertEqual(parts.count, 2)
        XCTAssertTrue(parts[0]["text"]?.contains("MEETING TRANSCRIPT") == true)
        XCTAssertTrue(parts[1]["text"]?.contains("MEETING METADATA") == true)

        let contents = try XCTUnwrap(req.bodyJSON["contents"] as? [[String: Any]])
        XCTAssertEqual(contents.map { $0["role"] as? String }, ["user", "model", "user"])
    }

    // MARK: - 9. DeepSeek `prompt_cache_hit_tokens` Fallback Parsing

    func testDeepSeekTopLevelCacheHitUsageParsing() throws {
        let json = Data("""
        {
          "choices": [{"finish_reason": "stop", "message": {"content": "OK"}}],
          "usage": {
            "prompt_tokens": 4000,
            "completion_tokens": 100,
            "prompt_cache_hit_tokens": 3500,
            "prompt_cache_miss_tokens": 500
          }
        }
        """.utf8)
        let res = try LLMService.parseOpenAICompatibleCompletion(data: json)
        XCTAssertEqual(res.text, "OK")
        XCTAssertEqual(res.usage?.inputTokens, 4000)
        XCTAssertEqual(res.usage?.cachedInputTokens, 3500)
        XCTAssertEqual(res.usage?.outputTokens, 100)
    }

    // MARK: - 10. Quantitative Before-vs-After Cache Hit Simulation

    /// Models exact provider cache semantics (Anthropic multi-breakpoint, OpenRouter Gemini final-breakpoint,
    /// and OpenAI/local continuous prefix matching) on a realistic ~12k-token meeting transcript across
    /// multi-turn, multi-thread, summary-edit, and live-recording sessions.
    func testQuantitativeBeforeVsAfterCacheHitSimulation() {
        func approxTokens(_ text: String) -> Int {
            max(1, text.utf8.count / 4)
        }

        // Build realistic ~12,000-token meeting (220 utterances, ~220 chars each)
        var longSegments: [MeetingSegment] = []
        for i in 0..<220 {
            let isMe = (i % 2 == 0)
            longSegments.append(MeetingSegment(
                id: Int64(i + 1),
                meetingId: 500,
                channel: isMe ? .me : .remote,
                speakerLabel: isMe ? "Me" : "Alex",
                startSec: Double(i * 15),
                endSec: Double(i * 15 + 13),
                rawText: "Turn \(i): we reviewed the backend API latency, Core Audio Process Tap buffers, prompt caching breakpoints, database indexes, and rollout milestones for next Thursday's release."
            ))
        }

        // Legacy BEFORE prompt builder (exact pre-fix behavior)
        func legacySystemPrompt(title: String, hint: String, summary: String, segments: [MeetingSegment]) -> String {
            let transcript = segments.map { "[\(LLMService.formatTimestamp($0.startSec))] \($0.speakerLabel): \($0.displayText)" }.joined(separator: "\n")
            var s = "You are a helpful AI assistant inside MeMeet.\n=== MEETING DATA ===\nTitle: \(title)"
            if !hint.isEmpty { s += "\nContext / notes: \(hint)" }
            if !summary.isEmpty { s += "\n\nSummary:\n\(summary)" }
            s += "\n\nTranscript:\n\(transcript)"
            return s
        }

        // Simulator 1: Anthropic explicit breakpoint cache (matches longest cached block-prefix; 1.25x write, 0.10x read)
        struct AnthropicSim {
            var cachedPrefixes: Set<String> = []
            var totalInput = 0
            var totalCached = 0
            var totalWrite = 0

            mutating func send(blocks: [(text: String, cacheable: Bool)]) {
                var running = ""
                var bestHitTokens = 0
                var totalTokens = 0
                var prefixSnapshots: [(prefix: String, tokens: Int, cacheable: Bool)] = []

                for b in blocks {
                    let t = approxTokens(b.text)
                    totalTokens += t
                    running += "\u{1E}" + b.text
                    prefixSnapshots.append((running, totalTokens, b.cacheable))
                }

                // Check cached prefixes (Anthropic looks back up to 20 blocks from any cache_control breakpoint)
                if prefixSnapshots.contains(where: \.cacheable) {
                    for snap in prefixSnapshots where snap.tokens >= 1024 {
                        if cachedPrefixes.contains(snap.prefix) {
                            bestHitTokens = max(bestHitTokens, snap.tokens)
                        }
                    }
                    // Write new cache entries at each marked breakpoint >= 1024 tokens
                    var maxMarkedTokens = 0
                    for snap in prefixSnapshots where snap.cacheable && snap.tokens >= 1024 {
                        cachedPrefixes.insert(snap.prefix)
                        maxMarkedTokens = max(maxMarkedTokens, snap.tokens)
                    }
                    totalWrite += max(0, maxMarkedTokens - bestHitTokens)
                }

                totalInput += totalTokens
                totalCached += bestHitTokens
            }

            var hitRate: Double { totalInput > 0 ? Double(totalCached) / Double(totalInput) : 0 }
            var effectiveCostRatio: Double {
                guard totalInput > 0 else { return 1.0 }
                let uncached = max(0, totalInput - totalCached - totalWrite)
                let weighted = Double(uncached) * 1.0 + Double(totalWrite) * 1.25 + Double(totalCached) * 0.10
                return weighted / Double(totalInput)
            }
        }

        // Simulator 2: OpenRouter Gemini single final-breakpoint cache (0.25x read)
        struct GeminiExplicitSim {
            var cachedPrefixes: Set<String> = []
            var totalInput = 0
            var totalCached = 0

            mutating func send(blocks: [(text: String, cacheable: Bool)]) {
                var running = ""
                var totalTokens = 0
                var lastMarked: (prefix: String, tokens: Int)? = nil
                for b in blocks {
                    totalTokens += approxTokens(b.text)
                    running += "\u{1E}" + b.text
                    if b.cacheable {
                        lastMarked = (running, totalTokens)
                    }
                }
                if let bp = lastMarked, bp.tokens >= 1024 {
                    if cachedPrefixes.contains(bp.prefix) {
                        totalCached += bp.tokens
                    } else {
                        cachedPrefixes.insert(bp.prefix)
                    }
                }
                totalInput += totalTokens
            }

            var hitRate: Double { totalInput > 0 ? Double(totalCached) / Double(totalInput) : 0 }
        }

        // Simulator 3: OpenAI / Local KV-cache continuous prefix matching (1024-token floor, 128-token blocks)
        struct PrefixCacheSim {
            var seenPrompts: [String] = []
            var totalInput = 0
            var totalCached = 0

            mutating func send(prompt: String) {
                let totalTokens = approxTokens(prompt)
                var bestSharedBytes = 0
                for prev in seenPrompts {
                    let shared = zip(prev.utf8, prompt.utf8).prefix { $0 == $1 }.count
                    if shared > bestSharedBytes { bestSharedBytes = shared }
                }
                let sharedTokens = (bestSharedBytes / 4) / 128 * 128
                let cached = sharedTokens >= 1024 ? min(totalTokens, sharedTokens) : 0
                totalInput += totalTokens
                totalCached += cached
                seenPrompts.append(prompt)
            }

            var hitRate: Double { totalInput > 0 ? Double(totalCached) / Double(totalInput) : 0 }
        }

        // Build a realistic mixed workload:
        // - Thread 1: 15 Q&A exchanges (30 messages) -> then user generates Summary -> 15 more exchanges (total 60 messages, crosses suffix(20)!)
        // - Thread 2: 5 Q&A exchanges (10 messages) on the SAME meeting
        func makeBlockListNew(summary: String, segments: [MeetingSegment], history: [MeetingChatMessage], isLive: Bool = false) -> [(String, Bool)] {
            let sys = LLMService.buildMeetingChatSystemBlocks(
                title: "Q4 Architecture Sync",
                contextHint: "Alex, Me",
                summaryMarkdown: summary,
                segments: segments,
                isLiveRecording: isLive
            )
            let turns = LLMService.prepareChatTurns(history: history)
            var out: [(String, Bool)] = sys.map { ($0.text, $0.cacheable) }
            for (i, t) in turns.enumerated() {
                out.append(("\(t.role):\(t.content)", i == turns.count - 1))
            }
            return out
        }

        func makeBlockListNewGemini(summary: String, segments: [MeetingSegment], history: [MeetingChatMessage], isLive: Bool = false) -> [(String, Bool)] {
            let sys = LLMService.buildMeetingChatSystemBlocks(
                title: "Q4 Architecture Sync",
                contextHint: "Alex, Me",
                summaryMarkdown: summary,
                segments: segments,
                isLiveRecording: isLive
            )
            let turns = LLMService.prepareChatTurns(history: history)
            var out: [(String, Bool)] = sys.map { ($0.text, $0.cacheable) }
            for t in turns {
                out.append(("\(t.role):\(t.content)", false))
            }
            return out
        }

        func makeFlatPromptOld(summary: String, segments: [MeetingSegment], history: [MeetingChatMessage]) -> String {
            let sys = legacySystemPrompt(title: "Q4 Architecture Sync", hint: "Alex, Me", summary: summary, segments: segments)
            let turns = history.suffix(20).map { "\($0.role.rawValue):\($0.text)" }.joined(separator: "\n")
            return sys + "\n" + turns
        }

        func makeFlatPromptNew(summary: String, segments: [MeetingSegment], history: [MeetingChatMessage], isLive: Bool = false) -> String {
            let sys = SystemPromptBlock.flatten(LLMService.buildMeetingChatSystemBlocks(
                title: "Q4 Architecture Sync",
                contextHint: "Alex, Me",
                summaryMarkdown: summary,
                segments: segments,
                isLiveRecording: isLive
            ))
            let turns = LLMService.prepareChatTurns(history: history).map { "\($0.role):\($0.content)" }.joined(separator: "\n")
            return sys + "\n" + turns
        }

        var anthropicOld = AnthropicSim()
        var anthropicNew = AnthropicSim()
        var geminiOld = GeminiExplicitSim()
        var geminiNew = GeminiExplicitSim()
        var prefixOld = PrefixCacheSim()
        var prefixNew = PrefixCacheSim()

        // Generate 30 turns in Thread 1 (summary generated at turn 6) + 5 turns in Thread 2
        var thread1: [MeetingChatMessage] = []
        for q in 1...30 {
            let summary = q >= 6 ? "Key decisions: adopt prompt caching, ship Thursday. Action items: benchmark all providers." : ""
            thread1.append(MeetingChatMessage(id: Int64(q * 2 - 1), meetingId: 500, threadId: 1, role: .user, text: "Question \(q): explain point #\(q) from the call in detail."))

            // Old had NO cache_control on Anthropic/OpenRouter Gemini
            let oldFlat = makeFlatPromptOld(summary: summary, segments: longSegments, history: thread1)
            anthropicOld.send(blocks: [(oldFlat, false)])
            geminiOld.send(blocks: [(oldFlat, false)])
            prefixOld.send(prompt: oldFlat)

            // New
            anthropicNew.send(blocks: makeBlockListNew(summary: summary, segments: longSegments, history: thread1))
            geminiNew.send(blocks: makeBlockListNewGemini(summary: summary, segments: longSegments, history: thread1))
            prefixNew.send(prompt: makeFlatPromptNew(summary: summary, segments: longSegments, history: thread1))

            thread1.append(MeetingChatMessage(id: Int64(q * 2), meetingId: 500, threadId: 1, role: .assistant, text: "Detailed answer for question \(q) quoting Alex at 05:00 with action items and context. " + String(repeating: "details ", count: 60)))
        }

        // Thread 2: 5 questions on the same meeting
        var thread2: [MeetingChatMessage] = []
        let finalSummary = "Key decisions: adopt prompt caching, ship Thursday. Action items: benchmark all providers."
        for q in 1...5 {
            thread2.append(MeetingChatMessage(id: Int64(100 + q * 2 - 1), meetingId: 500, threadId: 2, role: .user, text: "Thread 2 Question \(q): list risks mentioned by Alex."))
            let oldFlat = makeFlatPromptOld(summary: finalSummary, segments: longSegments, history: thread2)
            anthropicOld.send(blocks: [(oldFlat, false)])
            geminiOld.send(blocks: [(oldFlat, false)])
            prefixOld.send(prompt: oldFlat)

            anthropicNew.send(blocks: makeBlockListNew(summary: finalSummary, segments: longSegments, history: thread2))
            geminiNew.send(blocks: makeBlockListNewGemini(summary: finalSummary, segments: longSegments, history: thread2))
            prefixNew.send(prompt: makeFlatPromptNew(summary: finalSummary, segments: longSegments, history: thread2))

            thread2.append(MeetingChatMessage(id: Int64(100 + q * 2), meetingId: 500, threadId: 2, role: .assistant, text: "Thread 2 answer \(q) citing transcript timestamps. " + String(repeating: "context ", count: 50)))
        }

        // Live recording scenario: 10 questions while segments grow 50 -> 95 (5 new segments per question)
        var liveAnthropicOld = AnthropicSim()
        var liveAnthropicNew = AnthropicSim()
        var livePrefixOld = PrefixCacheSim()
        var livePrefixNew = PrefixCacheSim()
        var liveHist: [MeetingChatMessage] = []
        for q in 0..<10 {
            let segCount = 50 + q * 5
            let liveSlice = Array(longSegments.prefix(segCount))
            liveHist.append(MeetingChatMessage(id: Int64(200 + q * 2), meetingId: 501, threadId: 3, role: .user, text: "Live question \(q): what was just agreed?"))
            let oldFlat = makeFlatPromptOld(summary: "", segments: liveSlice, history: liveHist)
            liveAnthropicOld.send(blocks: [(oldFlat, false)])
            livePrefixOld.send(prompt: oldFlat)

            liveAnthropicNew.send(blocks: makeBlockListNew(summary: "", segments: liveSlice, history: liveHist, isLive: true))
            livePrefixNew.send(prompt: makeFlatPromptNew(summary: "", segments: liveSlice, history: liveHist, isLive: true))

            liveHist.append(MeetingChatMessage(id: Int64(200 + q * 2 + 1), meetingId: 501, threadId: 3, role: .assistant, text: "Live reply \(q)."))
        }

        print(String(
            format: "BENCHMARK_MIXED | Anthropic: %.1f%% -> %.1f%% (cost %.2fx -> %.2fx) | OpenRouter-Gemini: %.1f%% -> %.1f%% | OpenAI/Local: %.1f%% -> %.1f%%",
            anthropicOld.hitRate * 100, anthropicNew.hitRate * 100, anthropicOld.effectiveCostRatio, anthropicNew.effectiveCostRatio,
            geminiOld.hitRate * 100, geminiNew.hitRate * 100,
            prefixOld.hitRate * 100, prefixNew.hitRate * 100
        ))
        print(String(
            format: "BENCHMARK_LIVE  | Anthropic: %.1f%% -> %.1f%% (cost %.2fx -> %.2fx) | OpenAI/Local: %.1f%% -> %.1f%%",
            liveAnthropicOld.hitRate * 100, liveAnthropicNew.hitRate * 100, liveAnthropicOld.effectiveCostRatio, liveAnthropicNew.effectiveCostRatio,
            livePrefixOld.hitRate * 100, livePrefixNew.hitRate * 100
        ))

        // Hard assertions proving massive improvement across every provider
        XCTAssertEqual(anthropicOld.hitRate, 0.0, accuracy: 0.001)
        XCTAssertGreaterThan(anthropicNew.hitRate, 0.90, "Anthropic hit rate should exceed 90% in multi-turn + multi-thread session")
        XCTAssertLessThan(anthropicNew.effectiveCostRatio, 0.25, "Anthropic effective input cost should drop by >75%")

        XCTAssertEqual(geminiOld.hitRate, 0.0, accuracy: 0.001)
        XCTAssertGreaterThan(geminiNew.hitRate, 0.70, "OpenRouter Gemini system-pinned cache should exceed 70% hit rate")

        XCTAssertGreaterThan(prefixNew.hitRate, prefixOld.hitRate + 0.08, "OpenAI/Local prefix hit rate must beat legacy sliding-window & summary-first layout")
        XCTAssertGreaterThan(prefixNew.hitRate, 0.90)

        XCTAssertEqual(liveAnthropicOld.hitRate, 0.0, accuracy: 0.001)
        XCTAssertGreaterThan(liveAnthropicNew.hitRate, 0.60, "Live chunked recording should hit cache on stable chunks even while growing")
        XCTAssertGreaterThanOrEqual(livePrefixNew.hitRate, livePrefixOld.hitRate - 0.005, "Live continuous flattening must not regress OpenAI/Local prefix hit rate")
    }
}
#endif
