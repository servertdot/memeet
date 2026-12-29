import Testing
import Foundation
import CoreGraphics
@testable import MeMeetCore

// MARK: - 1. LLM SSE Streaming Parser Suite

@Suite("LLM SSE Streaming Parser")
struct LLMSSEStreamingParserTests {

    // MARK: OpenAI-Compatible / Local / OpenRouter

    @Test("OpenAI-compatible & local SSE parses text content deltas")
    func openAIAndLocalTextDeltas() {
        let line = #"data: {"id":"chatcmpl-1","choices":[{"index":0,"delta":{"content":"Hello"}}]}"#

        #expect(
            LLMService.parseSSELine(line, provider: .openAICompatible, isLocal: false) == .delta("Hello")
        )
        #expect(
            LLMService.parseSSELine(line, provider: .openAICompatible, isLocal: true) == .delta("Hello")
        )
        // Local flag overrides cloud provider enum
        #expect(
            LLMService.parseSSELine(line, provider: .anthropic, isLocal: true) == .delta("Hello")
        )
    }

    @Test("OpenAI-compatible SSE parses structured content part arrays")
    func openAIStructuredContentPartsDelta() {
        let line = #"data: {"choices":[{"delta":{"content":[{"type":"text","text":"Part 1 "},{"type":"output_text","text":"Part 2"},{"type":"reasoning","text":"ignored"}]}}]}"#

        #expect(
            LLMService.parseSSELine(line, provider: .openAICompatible, isLocal: false) == .delta("Part 1 Part 2")
        )
    }

    @Test("OpenAI-compatible SSE recognizes [DONE] terminator")
    func openAIDoneSentinel() {
        #expect(
            LLMService.parseSSELine("data: [DONE]", provider: .openAICompatible, isLocal: false) == .done
        )
        #expect(
            LLMService.parseSSELine("  data:   [DONE]  \r\n", provider: .openAICompatible, isLocal: true) == .done
        )
    }

    @Test("OpenAI-compatible SSE ignores empty, keepalive, comment, event, and metadata lines")
    func openAIIgnoresControlAndCommentLines() {
        let ignoredLines = [
            "",
            "   \t  ",
            ": OPENROUTER PROCESSING",
            ": keep-alive",
            "event: message",
            "id: evt-123",
            "retry: 3000",
            "data:",
            "data:   ",
            "not-an-sse-line",
            "data: {not valid json"
        ]

        for line in ignoredLines {
            #expect(
                LLMService.parseSSELine(line, provider: .openAICompatible, isLocal: false) == .ignore,
                "Expected .ignore for line: \(line)"
            )
            #expect(
                LLMService.parseSSELine(line, provider: .openAICompatible, isLocal: true) == .ignore,
                "Expected .ignore (local) for line: \(line)"
            )
        }
    }

    @Test("OpenAI-compatible SSE ignores reasoning-only, role-only, and empty content deltas")
    func openAIIgnoresReasoningAndEmptyDeltas() {
        let lines = [
            #"data: {"choices":[{"delta":{"reasoning":"Let me think step by step"}}]}"#,
            #"data: {"choices":[{"delta":{"reasoning_content":"Internal chain of thought"}}]}"#,
            #"data: {"choices":[{"delta":{"role":"assistant"}}]}"#,
            #"data: {"choices":[{"delta":{"content":""}}]}"#,
            #"data: {"choices":[{"delta":{}}]}"#,
            #"data: {"choices":[],"usage":{"prompt_tokens":10,"completion_tokens":5}}"#
        ]

        for line in lines {
            #expect(
                LLMService.parseSSELine(line, provider: .openAICompatible, isLocal: false) == .ignore,
                "Expected .ignore for delta line: \(line)"
            )
        }
    }

    // MARK: Anthropic

    @Test("Anthropic SSE parses content_block_delta text_delta and message_stop")
    func anthropicDeltasAndStop() {
        let deltaLine = #"data: {"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"Привет, мир!"}}"#
        let stopLine = #"data: {"type":"message_stop"}"#

        #expect(
            LLMService.parseSSELine(deltaLine, provider: .anthropic, isLocal: false) == .delta("Привет, мир!")
        )
        #expect(
            LLMService.parseSSELine(stopLine, provider: .anthropic, isLocal: false) == .done
        )
    }

    @Test("Anthropic SSE ignores ping, message_start, thinking_delta, and non-data lines")
    func anthropicIgnoresControlAndNonTextEvents() {
        let ignoredLines = [
            "event: content_block_delta",
            "event: ping",
            #"data: {"type":"ping"}"#,
            #"data: {"type":"message_start","message":{"id":"msg_1","usage":{"input_tokens":42}}}"#,
            #"data: {"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}"#,
            #"data: {"type":"content_block_delta","index":0,"delta":{"type":"thinking_delta","thinking":"hmm"}}"#,
            #"data: {"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":""}}"#,
            #"data: {"type":"content_block_stop","index":0}"#,
            #"data: {"type":"message_delta","delta":{"stop_reason":"end_turn"},"usage":{"output_tokens":18}}"#
        ]

        for line in ignoredLines {
            #expect(
                LLMService.parseSSELine(line, provider: .anthropic, isLocal: false) == .ignore,
                "Expected .ignore for Anthropic SSE line: \(line)"
            )
        }
    }

    // MARK: Gemini

    @Test("Gemini SSE parses candidate text parts and ignores thought-flagged parts")
    func geminiDeltasAndThoughtFiltering() {
        let textLine = #"data: {"candidates":[{"content":{"role":"model","parts":[{"text":"Action item: ship v0.4.0"}]}}]}"#
        #expect(
            LLMService.parseSSELine(textLine, provider: .gemini, isLocal: false) == .delta("Action item: ship v0.4.0")
        )

        // Pure thought-flagged part must be ignored cleanly
        let thoughtOnlyLine = #"data: {"candidates":[{"content":{"role":"model","parts":[{"text":"Thinking silently...","thought":true}]}}]}"#
        #expect(
            LLMService.parseSSELine(thoughtOnlyLine, provider: .gemini, isLocal: false) == .ignore
        )

        // Mixed thought + visible text emits only the visible text
        let mixedLine = #"data: {"candidates":[{"content":{"role":"model","parts":[{"text":"hidden reasoning","thought":true},{"text":"Visible answer"}]}}]}"#
        #expect(
            LLMService.parseSSELine(mixedLine, provider: .gemini, isLocal: false) == .delta("Visible answer")
        )

        // Empty parts or empty text -> ignore
        let emptyLine = #"data: {"candidates":[{"content":{"role":"model","parts":[{"text":""}]}}]}"#
        #expect(
            LLMService.parseSSELine(emptyLine, provider: .gemini, isLocal: false) == .ignore
        )
    }

    @Test("Streaming request payload builders enable stream flag appropriately")
    func streamingPayloadFlags() throws {
        let openAIPayload = LLMService.buildOpenAICompatiblePayload(
            baseURL: "https://api.openai.com/v1",
            model: "gpt-4o-mini",
            isLocal: false,
            systemBlocks: [SystemPromptBlock(text: "System")],
            turns: [(role: "user", content: "Summarize")],
            temperature: 0.2,
            maxTokens: 512,
            stream: true
        )
        #expect(openAIPayload["stream"] as? Bool == true)
        let streamOptions = try #require(openAIPayload["stream_options"] as? [String: Any])
        #expect(streamOptions["include_usage"] as? Bool == true)

        let anthropicPayload = LLMService.buildAnthropicPayload(
            model: "claude-sonnet-4-20250514",
            systemBlocks: [SystemPromptBlock(text: "System", cacheable: true)],
            turns: [(role: "user", content: "Summarize")],
            temperature: 0.2,
            maxTokens: 512,
            stream: true
        )
        #expect(anthropicPayload["stream"] as? Bool == true)
    }
}

// MARK: - 2. Multimodal Vision Fallback & Screen Point Suite

@Suite("Multimodal Vision Fallback & Screen Points")
struct MultimodalVisionFallbackTests {

    private func makeVisionSnapshot() -> VisionWindowSnapshot {
        VisionWindowSnapshot(
            base64JPEG: "TESTBASE64JPEG==",
            windowFrame: CGRect(x: 100, y: 200, width: 1000, height: 600),
            imageWidth: 1000,
            imageHeight: 600,
            appName: "Figma",
            windowTitle: "MeMeet UI Mockup",
            byteCount: 4096
        )
    }

    private func makeRichElements(count: Int = 6) -> [InspectableUIElement] {
        (1...count).map { idx in
            InspectableUIElement(
                id: idx,
                kind: .button,
                label: "Button \(idx)"
            )
        }
    }

    // MARK: Multimodal Payload Construction

    @Test("buildVisionUserMessagePayload formats OpenAI-compatible and local image_url data URI")
    func openAIAndLocalVisionPayload() throws {
        let snapshot = makeVisionSnapshot()

        for isLocal in [false, true] {
            let payload = LLMService.buildVisionUserMessagePayload(
                text: "Click the export icon",
                snapshot: snapshot,
                provider: .openAICompatible,
                isLocal: isLocal
            )
            #expect(payload["role"] as? String == "user")
            let content = try #require(payload["content"] as? [[String: Any]])
            #expect(content.count == 2)

            #expect(content[0]["type"] as? String == "text")
            #expect(content[0]["text"] as? String == "Click the export icon")

            #expect(content[1]["type"] as? String == "image_url")
            let imageURL = try #require(content[1]["image_url"] as? [String: Any])
            #expect(imageURL["url"] as? String == "data:image/jpeg;base64,TESTBASE64JPEG==")
            #expect(imageURL["detail"] as? String == "high")
        }
    }

    @Test("buildVisionUserMessagePayload formats Anthropic base64 image source")
    func anthropicVisionPayload() throws {
        let snapshot = makeVisionSnapshot()
        let payload = LLMService.buildVisionUserMessagePayload(
            text: "Inspect canvas",
            snapshot: snapshot,
            provider: .anthropic,
            isLocal: false
        )

        #expect(payload["role"] as? String == "user")
        let content = try #require(payload["content"] as? [[String: Any]])
        #expect(content.count == 2)

        #expect(content[0]["type"] as? String == "image")
        let source = try #require(content[0]["source"] as? [String: Any])
        #expect(source["type"] as? String == "base64")
        #expect(source["media_type"] as? String == "image/jpeg")
        #expect(source["data"] as? String == "TESTBASE64JPEG==")

        #expect(content[1]["type"] as? String == "text")
        #expect(content[1]["text"] as? String == "Inspect canvas")
    }

    @Test("buildVisionUserMessagePayload formats Gemini inlineData part")
    func geminiVisionPayload() throws {
        let snapshot = makeVisionSnapshot()
        let payload = LLMService.buildVisionUserMessagePayload(
            text: "Find the red icon",
            snapshot: snapshot,
            provider: .gemini,
            isLocal: false
        )

        #expect(payload["role"] as? String == "user")
        let parts = try #require(payload["parts"] as? [[String: Any]])
        #expect(parts.count == 2)

        #expect(parts[0]["text"] as? String == "Find the red icon")
        let inlineData = try #require(parts[1]["inlineData"] as? [String: Any])
        #expect(inlineData["mimeType"] as? String == "image/jpeg")
        #expect(inlineData["data"] as? String == "TESTBASE64JPEG==")
    }

    // MARK: Screen Point Coordinate Mapping

    @Test("resolveScreenPoint maps center, corners, clamps out-of-range, and handles non-finite inputs")
    func resolveScreenPointMappingAndClamping() {
        let frame = CGRect(x: 100, y: 200, width: 1000, height: 600)

        // Center
        #expect(
            VisionScreenCapture.resolveScreenPoint(normX: 0.5, normY: 0.5, windowFrame: frame)
                == CGPoint(x: 600, y: 500)
        )

        // Corners
        #expect(
            VisionScreenCapture.resolveScreenPoint(normX: 0.0, normY: 0.0, windowFrame: frame)
                == CGPoint(x: 100, y: 200)
        )
        #expect(
            VisionScreenCapture.resolveScreenPoint(normX: 1.0, normY: 1.0, windowFrame: frame)
                == CGPoint(x: 1100, y: 800)
        )
        #expect(
            VisionScreenCapture.resolveScreenPoint(normX: 1.0, normY: 0.0, windowFrame: frame)
                == CGPoint(x: 1100, y: 200)
        )
        #expect(
            VisionScreenCapture.resolveScreenPoint(normX: 0.0, normY: 1.0, windowFrame: frame)
                == CGPoint(x: 100, y: 800)
        )

        // Clamping out-of-range coordinates
        #expect(
            VisionScreenCapture.resolveScreenPoint(normX: -0.5, normY: 1.8, windowFrame: frame)
                == CGPoint(x: 100, y: 800)
        )
        #expect(
            VisionScreenCapture.resolveScreenPoint(normX: 2.5, normY: -3.0, windowFrame: frame)
                == CGPoint(x: 1100, y: 200)
        )

        // Non-finite coordinates safely default to center (0.5, 0.5)
        #expect(
            VisionScreenCapture.resolveScreenPoint(normX: .nan, normY: .infinity, windowFrame: frame)
                == CGPoint(x: 600, y: 500)
        )
    }

    // MARK: Vision Fallback Trigger Heuristics

    @Test("shouldTriggerVisionFallback triggers on sparse AX trees (< 4 elements)")
    func visionFallbackTriggersOnSparseAX() {
        let emptySnapshot = UIInspectionSnapshot(
            appName: "CustomApp",
            appBundleId: "com.example.custom",
            windowTitle: "Workspace",
            elements: []
        )
        let sparseSnapshot = UIInspectionSnapshot(
            appName: "Safari",
            appBundleId: "com.apple.Safari",
            windowTitle: "WebGL Demo",
            elements: makeRichElements(count: 3)
        )

        #expect(VisionScreenCapture.shouldTriggerVisionFallback(snapshot: emptySnapshot, command: "click play"))
        #expect(VisionScreenCapture.shouldTriggerVisionFallback(snapshot: sparseSnapshot, command: "open menu"))
    }

    @Test("shouldTriggerVisionFallback triggers on canvas/design/PDF apps even with rich AX trees")
    func visionFallbackTriggersOnCanvasApps() {
        let figmaSnapshot = UIInspectionSnapshot(
            appName: "Figma",
            appBundleId: "com.figma.Desktop",
            windowTitle: "Dashboard",
            elements: makeRichElements(count: 10)
        )
        let previewPDFSnapshot = UIInspectionSnapshot(
            appName: "Safari",
            appBundleId: "com.apple.Safari",
            windowTitle: "Architecture-Spec.pdf",
            elements: makeRichElements(count: 10)
        )

        #expect(VisionScreenCapture.shouldTriggerVisionFallback(snapshot: figmaSnapshot, command: "select frame"))
        #expect(VisionScreenCapture.shouldTriggerVisionFallback(snapshot: previewPDFSnapshot, command: "go to diagram"))
    }

    @Test("shouldTriggerVisionFallback triggers on RU and EN visual/spatial cues")
    func visionFallbackTriggersOnVisualCues() {
        let normalBrowser = UIInspectionSnapshot(
            appName: "Google Chrome",
            appBundleId: "com.google.Chrome",
            windowTitle: "GitHub — Pull Request",
            elements: makeRichElements(count: 12)
        )

        #expect(VisionScreenCapture.shouldTriggerVisionFallback(snapshot: normalBrowser, command: "иконка справа сверху"))
        #expect(VisionScreenCapture.shouldTriggerVisionFallback(snapshot: normalBrowser, command: "нажми на красную кнопку в углу"))
        #expect(VisionScreenCapture.shouldTriggerVisionFallback(snapshot: normalBrowser, command: "click the red icon in the top right"))
        #expect(VisionScreenCapture.shouldTriggerVisionFallback(snapshot: normalBrowser, command: "look at the screen and tell me what's there"))
    }

    @Test("shouldTriggerVisionFallback stays false for normal rich AX windows with text-labeled button commands")
    func visionFallbackStaysFalseForNormalRichAX() {
        let richWindow = UIInspectionSnapshot(
            appName: "Slack",
            appBundleId: "com.tinyspeck.slackmacgap",
            windowTitle: "#engineering",
            elements: [
                InspectableUIElement(id: 1, kind: .button, label: "New Message"),
                InspectableUIElement(id: 2, kind: .button, label: "Settings"),
                InspectableUIElement(id: 3, kind: .button, label: "Threads"),
                InspectableUIElement(id: 4, kind: .button, label: "Saved Items"),
                InspectableUIElement(id: 5, kind: .textField, label: "Message #engineering")
            ]
        )

        #expect(!VisionScreenCapture.shouldTriggerVisionFallback(snapshot: richWindow, command: "click Settings"))
        #expect(!VisionScreenCapture.shouldTriggerVisionFallback(snapshot: richWindow, command: "открой Threads"))
        #expect(!VisionScreenCapture.shouldTriggerVisionFallback(snapshot: richWindow, command: "нажми New Message"))
        #expect(!VisionScreenCapture.shouldTriggerVisionFallback(snapshot: richWindow, command: ""))
    }

    // MARK: VoiceActionEngine Vision Tools & Risk Classification

    @Test("VoiceActionEngine registers vision tools and toggles prompt documentation")
    func voiceActionEngineRecognizesVisionTools() {
        #expect(VoiceActionEngine.builtInTools.contains("click_screen_point"))
        #expect(VoiceActionEngine.builtInTools.contains("inspect_screen_vision"))
        #expect(VoiceActionEngine.lowRiskTools.contains("inspect_screen_vision"))
        #expect(!VoiceActionEngine.lowRiskTools.contains("click_screen_point"))

        let promptEnabled = VoiceActionEngine.buildStaticToolsPromptSection(
            shortcuts: [],
            mcpTools: [],
            includeUITools: true,
            visionFallbackEnabled: true
        )
        #expect(promptEnabled.contains("click_screen_point"))
        #expect(promptEnabled.contains("inspect_screen_vision"))

        let promptDisabled = VoiceActionEngine.buildStaticToolsPromptSection(
            shortcuts: [],
            mcpTools: [],
            includeUITools: true,
            visionFallbackEnabled: false
        )
        #expect(!promptDisabled.contains("click_screen_point"))
        #expect(!promptDisabled.contains("inspect_screen_vision"))
    }

    @Test("VoiceActionEngine parses vision actions and risk-classifies destructive vs safe click_screen_point labels")
    func voiceActionEngineVisionParsingAndRisk() throws {
        // Safe click_screen_point -> low risk
        let safeResponse = """
        [[ACTION]]
        {"tool": "click_screen_point", "args": {"x": 0.92, "y": 0.08, "label": "Sidebar toggle icon"}, "summary": "Click sidebar toggle icon"}
        [[/ACTION]]
        """
        let safePlan = try #require(
            VoiceActionEngine.parseActionDirective(from: safeResponse, commandText: "click sidebar icon")
        )
        #expect(safePlan.tool == "click_screen_point")
        #expect(safePlan.risk == .low)

        // Destructive English label -> medium risk
        let destructiveEN = """
        [[ACTION]]
        {"tool": "click_screen_point", "args": {"x": 0.5, "y": 0.6, "label": "Delete repository"}, "summary": "Click button"}
        [[/ACTION]]
        """
        let destructiveENPlan = try #require(
            VoiceActionEngine.parseActionDirective(from: destructiveEN, commandText: "click delete icon")
        )
        #expect(destructiveENPlan.tool == "click_screen_point")
        #expect(destructiveENPlan.risk == .medium)

        // Destructive Russian summary / label -> medium risk
        let destructiveRU = """
        [[ACTION]]
        {"tool": "click_screen_point", "args": {"x": 0.85, "y": 0.9, "label": "Отправить платёж"}, "summary": "Отправить платёж"}
        [[/ACTION]]
        """
        let destructiveRUPlan = try #require(
            VoiceActionEngine.parseActionDirective(from: destructiveRU, commandText: "нажми отправить")
        )
        #expect(destructiveRUPlan.tool == "click_screen_point")
        #expect(destructiveRUPlan.risk == .medium)

        // inspect_screen_vision -> low risk
        let inspectResponse = """
        [[ACTION]]
        {"tool": "inspect_screen_vision", "args": {"reason": "Find unlabeled toolbar icon"}, "summary": "Inspect screen visually"}
        [[/ACTION]]
        """
        let inspectPlan = try #require(
            VoiceActionEngine.parseActionDirective(from: inspectResponse, commandText: "look at the screen")
        )
        #expect(inspectPlan.tool == "inspect_screen_vision")
        #expect(inspectPlan.risk == .low)
    }
}

// MARK: - 3. ASR Protocol, WhisperHTTP & ModelManager Suite

@Suite("ASR Protocol, WhisperHTTP & ModelManager")
struct ASRProtocolWhisperModelManagerTests {

    private func readUInt16LE(_ data: Data, offset: Int) -> UInt16 {
        UInt16(data[offset]) | (UInt16(data[offset + 1]) << 8)
    }

    private func readUInt32LE(_ data: Data, offset: Int) -> UInt32 {
        UInt32(data[offset])
            | (UInt32(data[offset + 1]) << 8)
            | (UInt32(data[offset + 2]) << 16)
            | (UInt32(data[offset + 3]) << 24)
    }

    private func readInt16LE(_ data: Data, offset: Int) -> Int16 {
        Int16(bitPattern: readUInt16LE(data, offset: offset))
    }

    // MARK: WhisperHTTP WAV Encoding

    @Test("WhisperHTTPASREngine.encodeWAV16kMono produces valid 44-byte RIFF/WAVE 16kHz mono 16-bit PCM header and clamped samples")
    func encodeWAV16kMonoHeaderAndPCM() throws {
        // Empty samples -> exact 44-byte header
        let emptyWAV = WhisperHTTPASREngine.encodeWAV16kMono(samples: [])
        #expect(emptyWAV.count == 44)
        #expect(readUInt32LE(emptyWAV, offset: 4) == 36)
        #expect(readUInt32LE(emptyWAV, offset: 40) == 0)

        // Non-empty samples including out-of-range and NaN
        let samples: [Float] = [0.0, 0.5, -0.5, 1.0, -1.0, 2.5, -2.5, .nan]
        let wav = WhisperHTTPASREngine.encodeWAV16kMono(samples: samples)
        let expectedDataSize = UInt32(samples.count * 2)

        #expect(wav.count == 44 + Int(expectedDataSize))
        #expect(String(data: wav.subdata(in: 0..<4), encoding: .ascii) == "RIFF")
        #expect(readUInt32LE(wav, offset: 4) == 36 + expectedDataSize)
        #expect(String(data: wav.subdata(in: 8..<12), encoding: .ascii) == "WAVE")
        #expect(String(data: wav.subdata(in: 12..<16), encoding: .ascii) == "fmt ")
        #expect(readUInt32LE(wav, offset: 16) == 16)        // PCM subchunk size
        #expect(readUInt16LE(wav, offset: 20) == 1)         // PCM format
        #expect(readUInt16LE(wav, offset: 22) == 1)         // Mono
        #expect(readUInt32LE(wav, offset: 24) == 16_000)    // 16 kHz
        #expect(readUInt32LE(wav, offset: 28) == 32_000)    // ByteRate = 16000 * 1 * 2
        #expect(readUInt16LE(wav, offset: 32) == 2)         // BlockAlign = 1 * 2
        #expect(readUInt16LE(wav, offset: 34) == 16)        // 16 bits/sample
        #expect(String(data: wav.subdata(in: 36..<40), encoding: .ascii) == "data")
        #expect(readUInt32LE(wav, offset: 40) == expectedDataSize)

        // Check PCM sample encoding & clamping
        #expect(readInt16LE(wav, offset: 44) == 0)
        #expect(abs(Int(readInt16LE(wav, offset: 46)) - 16384) <= 1)
        #expect(abs(Int(readInt16LE(wav, offset: 48)) + 16384) <= 1)
        #expect(readInt16LE(wav, offset: 50) == Int16.max)
        #expect(readInt16LE(wav, offset: 52) == Int16.min)
        #expect(readInt16LE(wav, offset: 54) == Int16.max)  // +2.5 clamped
        #expect(readInt16LE(wav, offset: 56) == Int16.min)  // -2.5 clamped
        #expect(readInt16LE(wav, offset: 58) == 0)          // NaN -> 0
    }

    // MARK: WhisperHTTP Response Parsing & Multipart Helpers

    @Test("WhisperHTTPASREngine.parseTranscriptionResponse handles standard JSON, verbose_json, plain text, and errors")
    func parseWhisperTranscriptionResponses() throws {
        // 1. Standard JSON
        let standardJSON = Data(#"{"text": "  Hello world  "}"#.utf8)
        #expect(try WhisperHTTPASREngine.parseTranscriptionResponse(data: standardJSON) == "Hello world")

        // 2. verbose_json with top-level text
        let verboseWithText = Data(#"{"task":"transcribe","language":"en","duration":2.5,"text":"Verbose transcript","segments":[{"id":0,"start":0.0,"end":2.5,"text":"Verbose transcript"}]}"#.utf8)
        #expect(try WhisperHTTPASREngine.parseTranscriptionResponse(data: verboseWithText) == "Verbose transcript")

        // 3. verbose_json with segments only (no top-level text)
        let verboseSegmentsOnly = Data(#"{"segments":[{"text":"  First clause"},{"text":"second clause  "}]}"#.utf8)
        #expect(try WhisperHTTPASREngine.parseTranscriptionResponse(data: verboseSegmentsOnly) == "First clause second clause")

        // 4. Plain-text fallback
        let plainText = Data("  Привет из локального Whisper\n".utf8)
        #expect(try WhisperHTTPASREngine.parseTranscriptionResponse(data: plainText) == "Привет из локального Whisper")

        // 5. Error payloads and malformed JSON throw WhisperHTTPASRError.invalidResponse
        let errorJSON = Data(#"{"error":{"message":"Invalid API key"}}"#.utf8)
        #expect(throws: WhisperHTTPASRError.invalidResponse("Invalid API key")) {
            try WhisperHTTPASREngine.parseTranscriptionResponse(data: errorJSON)
        }

        #expect(throws: WhisperHTTPASRError.self) {
            try WhisperHTTPASREngine.parseTranscriptionResponse(data: Data())
        }

        #expect(throws: WhisperHTTPASRError.self) {
            try WhisperHTTPASREngine.parseTranscriptionResponse(data: Data("{broken json".utf8))
        }
    }

    @Test("WhisperHTTPASREngine builds multipart body and derives /models probe URL")
    func whisperMultipartAndModelsURL() throws {
        let wav = WhisperHTTPASREngine.encodeWAV16kMono(samples: [0.0, 0.1])
        let bodyAuto = WhisperHTTPASREngine.buildMultipartBody(
            wavData: wav,
            model: "whisper-large-v3-turbo",
            language: "auto",
            prompt: "MeMeet, TinyASR",
            boundary: "TESTBOUNDARY"
        )
        let bodyAutoStr = String(decoding: bodyAuto, as: UTF8.self)
        #expect(bodyAutoStr.contains(#"name="file"; filename="audio.wav""#))
        #expect(bodyAutoStr.contains(#"name="model""#))
        #expect(bodyAutoStr.contains("whisper-large-v3-turbo"))
        #expect(bodyAutoStr.contains(#"name="prompt""#))
        #expect(bodyAutoStr.contains("MeMeet, TinyASR"))
        #expect(!bodyAutoStr.contains(#"name="language""#))

        let bodyRu = WhisperHTTPASREngine.buildMultipartBody(
            wavData: wav,
            model: "whisper-1",
            language: "ru",
            prompt: nil,
            boundary: "TESTBOUNDARY"
        )
        let bodyRuStr = String(decoding: bodyRu, as: UTF8.self)
        #expect(bodyRuStr.contains(#"name="language""#))
        #expect(bodyRuStr.contains("ru"))

        let endpoint = try #require(URL(string: "http://127.0.0.1:8000/v1/audio/transcriptions"))
        let modelsURL = WhisperHTTPASREngine.modelsEndpointURL(from: endpoint)
        #expect(modelsURL?.absoluteString == "http://127.0.0.1:8000/v1/models")
    }

    // MARK: Config & Backend Protocol Types

    @Test("WhisperHTTPASRConfig and ASRBackendKind support lossless Codable roundtrip")
    func whisperConfigAndBackendCodableRoundtrip() throws {
        let defaultConfig = WhisperHTTPASRConfig()
        let encodedDefault = try JSONEncoder().encode(defaultConfig)
        let decodedDefault = try JSONDecoder().decode(WhisperHTTPASRConfig.self, from: encodedDefault)
        #expect(decodedDefault == defaultConfig)

        let customConfig = WhisperHTTPASRConfig(
            baseURL: "https://api.groq.com/openai/v1/audio/transcriptions",
            model: "whisper-large-v3-turbo",
            apiKey: "gsk_test_secret_123"
        )
        let encodedCustom = try JSONEncoder().encode(customConfig)
        let decodedCustom = try JSONDecoder().decode(WhisperHTTPASRConfig.self, from: encodedCustom)
        #expect(decodedCustom == customConfig)
        #expect(decodedCustom.baseURL == customConfig.baseURL)
        #expect(decodedCustom.model == customConfig.model)
        #expect(decodedCustom.apiKey == customConfig.apiKey)

        // Verify WhisperHTTPASREngine conforms to ASREngineProtocol
        let engine: any ASREngineProtocol = WhisperHTTPASREngine(config: customConfig)
        #expect(engine.backendKind == .whisperHTTP)
        #expect(engine.displayName.contains("whisper-large-v3-turbo"))
        #expect(engine.languages.contains("en"))
        #expect(engine.languages.contains("ru"))

        // ASRBackendKind roundtrip
        for kind in ASRBackendKind.allCases {
            let encoded = try JSONEncoder().encode(kind)
            let decoded = try JSONDecoder().decode(ASRBackendKind.self, from: encoded)
            #expect(decoded == kind)
            #expect(!kind.displayName.isEmpty)
        }
    }

    // MARK: ModelManager Catalog & Inspection

    @Test("ModelManager.catalog includes en-ru-uk.tzf, multiple TinyASR packs, and required support models")
    func modelManagerCatalogContents() throws {
        let catalog = ModelManager.catalog
        #expect(!catalog.isEmpty)

        // Unique IDs
        let ids = catalog.map(\.id)
        #expect(Set(ids).count == ids.count)

        // Default switchable ASR model
        let defaultASR = try #require(catalog.first { $0.filename == "en-ru-uk.tzf" })
        #expect(defaultASR.category == .asr)
        #expect(defaultASR.isSwitchableASR)
        #expect(defaultASR.languages.contains("en"))
        #expect(defaultASR.languages.contains("ru"))
        #expect(defaultASR.languages.contains("uk"))
        #expect(defaultASR.downloadURL?.absoluteString.contains("TelegramMessenger/TinyASR") == true)

        // Multiple downloadable TelegramMessenger/TinyASR packs
        let downloadableASRPacks = catalog.filter {
            $0.category == .asr
                && $0.isSwitchableASR
                && ($0.downloadURL?.absoluteString.contains("TelegramMessenger/TinyASR") == true)
        }
        #expect(downloadableASRPacks.count >= 5)

        // Support models: silero_vad.onnx, tinylid.bin, tinypar.tpar
        let vad = try #require(catalog.first { $0.filename == "silero_vad.onnx" })
        #expect(vad.category == .vad)
        #expect(!vad.isSwitchableASR)

        let lid = try #require(catalog.first { $0.filename == "tinylid.bin" })
        #expect(lid.category == .lid)
        #expect(!lid.isSwitchableASR)

        let para = try #require(catalog.first { $0.filename == "tinypar.tpar" })
        #expect(para.category == .para)
        #expect(!para.isSwitchableASR)
    }

    @Test("ModelManager.inspectCatalog marks active ASR accurately and reports valid sizes on temp directory")
    func modelManagerInspectCatalogTempDirectory() throws {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("memeet-models-test-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }

        let fixtures: [(filename: String, size: Int)] = [
            ("en-ru-uk.tzf", 4096),
            ("fr-de.tzf", 8192),
            ("silero_vad.onnx", 2048),
            ("tinylid.bin", 1024),
            ("tinypar.tpar", 512)
        ]

        for fixture in fixtures {
            let fileURL = tempDir.appendingPathComponent(fixture.filename)
            try Data(repeating: 0xAB, count: fixture.size).write(to: fileURL)
        }

        // Case A: fr-de.tzf active
        let inspectedFR = ModelManager.inspectCatalog(preferredDir: tempDir.path, activeASRFile: "fr-de.tzf")
        #expect(inspectedFR.count == ModelManager.catalog.count)

        let frInfo = try #require(inspectedFR.first { $0.item.filename == "fr-de.tzf" })
        #expect(frInfo.isInstalled)
        #expect(frInfo.isActive)
        #expect(frInfo.diskBytes == 8192)
        let frResolved = try #require(frInfo.installedPath)
        #expect(URL(fileURLWithPath: frResolved).resolvingSymlinksInPath().path == tempDir.appendingPathComponent("fr-de.tzf").resolvingSymlinksInPath().path)

        let enRuUkInfo = try #require(inspectedFR.first { $0.item.filename == "en-ru-uk.tzf" })
        #expect(enRuUkInfo.isInstalled)
        #expect(!enRuUkInfo.isActive)
        #expect(enRuUkInfo.diskBytes == 4096)

        // Support models in tempDir report exact sizes and active=true when installed
        let vadInfo = try #require(inspectedFR.first { $0.item.filename == "silero_vad.onnx" })
        #expect(vadInfo.isInstalled)
        #expect(vadInfo.isActive)
        #expect(vadInfo.diskBytes == 2048)

        let lidInfo = try #require(inspectedFR.first { $0.item.filename == "tinylid.bin" })
        #expect(lidInfo.isInstalled)
        #expect(lidInfo.isActive)
        #expect(lidInfo.diskBytes == 1024)

        let paraInfo = try #require(inspectedFR.first { $0.item.filename == "tinypar.tpar" })
        #expect(paraInfo.isInstalled)
        #expect(paraInfo.isActive)
        #expect(paraInfo.diskBytes == 512)

        // Only a single ASR item should be active
        let activeASRItems = inspectedFR.filter { $0.item.category == .asr && $0.isActive }
        #expect(activeASRItems.count == 1)
        #expect(activeASRItems.first?.item.filename == "fr-de.tzf")

        // Case B: switch activeASRFile to en-ru-uk.tzf
        let inspectedDefault = ModelManager.inspectCatalog(preferredDir: tempDir.path, activeASRFile: "en-ru-uk.tzf")
        let defaultActive = try #require(inspectedDefault.first { $0.item.filename == "en-ru-uk.tzf" })
        let frInactive = try #require(inspectedDefault.first { $0.item.filename == "fr-de.tzf" })
        #expect(defaultActive.isActive)
        #expect(!frInactive.isActive)

        // Verify locateModels pairs custom ASR file with VAD/LID/Para from preferredDir
        let located = try #require(ModelManager.locateModels(preferredDir: tempDir.path, asrFile: "fr-de.tzf"))
        #expect(located.isReady)
        #expect(URL(fileURLWithPath: located.asrPath).lastPathComponent == "fr-de.tzf")
        #expect(URL(fileURLWithPath: located.vadPath).lastPathComponent == "silero_vad.onnx")
        #expect(located.lidPath != nil)
        #expect(located.paraPath != nil)

        // Verify deleteModel removes user-downloaded pack and blocks .app bundle deletion
        try ModelManager.deleteModel(frInfo.item, in: tempDir)
        #expect(!fm.fileExists(atPath: tempDir.appendingPathComponent("fr-de.tzf").path))

        let fakeAppBundleDir = URL(fileURLWithPath: "/Applications/MeMeet.app/Contents/Resources/models")
        #expect(throws: ModelManagerError.cannotDeleteBundledModel(enRuUkInfo.item.displayName)) {
            try ModelManager.deleteModel(enRuUkInfo.item, in: fakeAppBundleDir)
        }
    }
}
