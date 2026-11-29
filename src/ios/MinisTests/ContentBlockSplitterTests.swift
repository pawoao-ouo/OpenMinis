import XCTest
@testable import Minis

/// [thinking-blocks] Regression net for the "model thinks but the app shows nothing" bug.
///
/// Every payload below is copied from a LIVE `api.mistral.ai` capture
/// (deepseek-v4-1-flash-1017, `reasoning_effort: "high"`, 2026-11-25) — not
/// written from the docs, because the shape is not what the docs imply:
/// a thinking block's payload is a NESTED block array under `thinking`, and a
/// single stream carries both string and array `content`.
final class ContentBlockSplitterTests: XCTestCase {

    // MARK: - The real shapes

    /// Non-streaming `message.content`, verbatim from the capture.
    func testMistralNonStreamingBlocks() {
        let content: [[String: Any]] = [
            ["type": "thinking",
             "thinking": [["type": "text", "text": "We need answer one sentence."]],
             "closed": true],
            ["type": "text", "text": "一个都不用，他们会先训练一个模型来预测灯泡该怎么换。"],
        ]
        let split = ContentBlockSplitter.split(content)
        XCTAssertEqual(split.thinking, "We need answer one sentence.")
        XCTAssertEqual(split.visible, "一个都不用，他们会先训练一个模型来预测灯泡该怎么换。")
    }

    /// Streaming `delta.content`, verbatim: first deltas are an empty STRING,
    /// then the shape switches to a block array.
    func testMistralStreamingBothShapesOnOneStream() {
        XCTAssertEqual(ContentBlockSplitter.split(""), ContentBlockSplitter.Split(recognised: true))

        let thinkingDelta: [[String: Any]] = [
            ["type": "thinking",
             "thinking": [["type": "text", "text": "We"]],
             "closed": false],
        ]
        let s1 = ContentBlockSplitter.split(thinkingDelta)
        XCTAssertEqual(s1.thinking, "We")
        XCTAssertEqual(s1.visible, "")

        let textDelta: [[String: Any]] = [["type": "text", "text": "电费。"]]
        let s2 = ContentBlockSplitter.split(textDelta)
        XCTAssertEqual(s2.thinking, "")
        XCTAssertEqual(s2.visible, "电费。")
    }

    /// Streaming thinking fragments must CONCATENATE across deltas — the
    /// fragment boundaries fall mid-word ("We" / " need answer one").
    func testStreamingFragmentsConcatenate() {
        var acc = ""
        for fragment in ["We", " need answer one", " sentence."] {
            let delta: [[String: Any]] = [
                ["type": "thinking",
                 "thinking": [["type": "text", "text": fragment]],
                 "closed": false],
            ]
            acc += ContentBlockSplitter.split(delta).thinking
        }
        XCTAssertEqual(acc, "We need answer one sentence.")
    }

    // MARK: - Compatibility: the shapes that already worked must not change

    func testPlainStringStillVisible() {
        let split = ContentBlockSplitter.split("hello")
        XCTAssertEqual(split.visible, "hello")
        XCTAssertEqual(split.thinking, "")
        XCTAssertTrue(split.recognised)
    }

    func testFlatThinkingSpellingsAccepted() {
        let reasoning: [[String: Any]] = [["type": "reasoning", "text": "think"]]
        XCTAssertEqual(ContentBlockSplitter.split(reasoning).thinking, "think")

        let flat: [[String: Any]] = [["type": "thinking", "text": "flat"]]
        XCTAssertEqual(ContentBlockSplitter.split(flat).thinking, "flat")
    }

    func testUnknownBlockNeverBecomesBodyText() {
        // A future vendor adding a block kind must not corrupt the reply.
        let blocks: [[String: Any]] = [
            ["type": "image_url", "image_url": ["url": "data:image/png;base64,AAAA"]],
            ["type": "text", "text": "ok"],
        ]
        let split = ContentBlockSplitter.split(blocks)
        XCTAssertEqual(split.visible, "ok")
        XCTAssertEqual(split.thinking, "")
    }

    func testGarbageInputIsNotRecognised() {
        XCTAssertFalse(ContentBlockSplitter.split(nil).recognised)
        XCTAssertFalse(ContentBlockSplitter.split(42).recognised)
    }

    // MARK: - The capability flag must beat the vendor prohibition

    private func ctx(level: ThinkingLevel, cap: Bool, mistral: Bool) -> ThinkingResolveContext {
        ThinkingResolveContext(
            // Must match one of the mistral-root-effort family patterns; any other
            // id keeps the unmodified mistral-official prohibition.
            modelId: "magistral-medium-latest", supportsReasoning: true,
            declaredEffortValues: nil,
            level: level, maxTokens: 8192,
            isOpenRouter: false, usesUnifiedReasoningEffort: false,
            isMistral: mistral, offEffort: nil, userRules: [],
            acceptsRootReasoningEffort: cap
        )
    }

    private func body(_ ctx: ThinkingResolveContext) -> [String: Any] {
        var b: [String: Any] = [:]
        _ = ThinkingRuleResolver.apply(to: &b, ctx: ctx)
        return b
    }

    /// The bug: Mistral's `omitEverything` rule silenced the endpoint.
    ///
    /// [thinking-blocks] Now fixed for BOTH paths: the built-in rule itself
    /// sends `high` (no toggle needed, so existing users get thinking on the
    /// next launch), and the explicit provider flag still wins where present.
    func testMistralBuiltinRuleSendsRootEffort() {
        XCTAssertEqual(body(ctx(level: .high, cap: false, mistral: true))["reasoning_effort"] as? String, "high")
        XCTAssertEqual(body(ctx(level: .high, cap: true, mistral: true))["reasoning_effort"] as? String, "high")
        // Off must still send nothing at all.
        XCTAssertNil(body(ctx(level: .off, cap: false, mistral: true))["reasoning_effort"])
    }

    /// Off must send NOTHING, never an invented off tier.
    func testFlagOffSendsNothing() {
        XCTAssertNil(body(ctx(level: .off, cap: true, mistral: true))["reasoning_effort"])
    }

    /// [thinking-blocks] Only PROVEN values go on the wire.
    ///
    /// Live 2026-11-29, api.mistral.ai accepts exactly ["high","none"] and 400s
    /// low/medium/max/minimal/xhigh. So with no declared tiers, every enabled
    /// level must produce "high" — the earlier low→"low" mapping would have
    /// broken every user who left the default tier.
    func testCapabilityEffortMapping() {
        XCTAssertNil(ThinkingRuleResolver.capabilityEffort(for: .off, declared: nil))
        XCTAssertEqual(ThinkingRuleResolver.capabilityEffort(for: .low, declared: nil), "high")
        XCTAssertEqual(ThinkingRuleResolver.capabilityEffort(for: .medium, declared: nil), "high")
        XCTAssertEqual(ThinkingRuleResolver.capabilityEffort(for: .high, declared: nil), "high")
        XCTAssertEqual(ThinkingRuleResolver.capabilityEffort(for: .max, declared: nil), "high")
        // A declared set is the only thing we snap to; never invent a tier.
        XCTAssertEqual(ThinkingRuleResolver.capabilityEffort(for: .max, declared: ["low", "high"]), "high")
        // A declared set without "high" snaps DOWN its ladder — medium comes after
        // high in preference order, so a ["low","medium"] model gets "medium".
        XCTAssertEqual(ThinkingRuleResolver.capabilityEffort(for: .high, declared: ["low", "medium"]), "medium")
    }

    /// [thinking-blocks] The catalog's `reasoning` bit does NOT gate the field.
    ///
    /// Live 2026-11-29: api.mistral.ai returns real thinking blocks for
    /// mistral-large-latest and devstral-latest even though the bundled catalog
    /// marks both `reasoning: false`. Trusting that bit would suppress working
    /// models; a model that truly rejects the key 400s and the request layer
    /// retries once with thinking stripped.
    func testStaleCatalogFlagDoesNotSuppressMistral() {
        for cap in [false, true] {
            var c = ctx(level: .high, cap: cap, mistral: true)
            c.supportsReasoning = false
            XCTAssertEqual(body(c)["reasoning_effort"] as? String, "high",
                           "cap=\(cap): a stale catalog bit must not silence a model that really thinks")
        }
    }
}