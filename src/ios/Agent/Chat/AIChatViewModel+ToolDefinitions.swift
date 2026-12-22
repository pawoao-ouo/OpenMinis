import Foundation

// MARK: - Tool Definitions (Canonical)

extension AIChatViewModel {

    /// [T-ios-vision-branch-mismatch #182] THE single source of truth for
    /// "can the model that will actually receive this turn see images itself".
    ///
    /// Both the `read_image` registration (which picks the tool DESCRIPTION) and
    /// its handler (which picks pixels-vs-Vision-Group) must agree, or the model
    /// is told one thing and handed another. They previously each wrote
    /// `selectedModel.capabilities.supportedModalities.contains(.imageInput)` —
    /// textually identical, yet wrong: `selectedModel` is the @Published UI
    /// property, while the REQUEST is built from `resolveCurrentEntry()` (see
    /// `activeModel` in runAgentLoop). With group routing or a session binding
    /// those are different models, so a text-only model could be registered with
    /// the Vision Group tool description and then served by the native pixel
    /// branch — returning metadata and no description at all.
    ///
    /// Resolve from the same entry the request uses, and fall back to
    /// `selectedModel` only when that resolution fails.
    var activeModelHasNativeVision: Bool {
        let model = resolveCurrentEntry()?.model ?? selectedModel
        return model.capabilities.supportedModalities.contains(.imageInput)
    }

    // MARK: - Tool Definitions (Canonical)

    func makeAgentTools() -> [AgentToolDefinition] {
        // [T-memory-toggle-gates-injection-and-tools-ios] memory_get and
        // memory_write are conditionally registered. When the per-session
        // toggle is off, drop both tool definitions so the LLM never sees
        // them. The system prompt also switches to a "memory disabled"
        // wording (see baseSystemPrompt below) so the model can correctly
        // tell the user to re-enable memory via /memory or Settings.
        let includeMemoryTools = memoryEnabled
        var tools: [AgentToolDefinition] = [
            AgentToolDefinition(
                name: "shell_execute",
                description: "Execute a command in an isolated Linux process (iSH/Alpine Linux). The command runs via /bin/sh -c with stdout and stderr captured separately via pipes. Each invocation spawns a fresh process — there is no shared terminal session. Default timeout is 15 minutes.",
                parameters: [
                    "tool_title": AgentToolParam(type: .string, description: "A concise 5-10 word summary of what this tool call does, shown to the user (e.g. 'Install Python data analysis packages', 'List files in home directory'). Use the same language as the user."),
                    "command": AgentToolParam(type: .string, description: "The shell command to execute. Supports multi-line commands directly — no special escaping needed. Keep under 1000 chars; for longer scripts, write to a file with file_write first, then run it."),
                    "timeout": AgentToolParam(type: .integer, description: "Timeout in seconds (default: 900). Use a larger value for long-running commands like package installs."),
                    "delay": AgentToolParam(type: .integer, description: "Delay in seconds before execution begins. The tool blocks the agent flow during this wait WITHOUT occupying the iSH shell, so other concurrent tasks can use it. Use this instead of sleep commands to avoid resource contention."),
                ],
                required: ["tool_title", "command"],
                propertyOrdering: ["tool_title", "command", "timeout", "delay"]
            ),
            AgentToolDefinition(
                name: "file_read",
                description: "Read a file from the Linux filesystem. Faster than shell_execute for reading files — no shell overhead. Returns file content with metadata. Rejects binary files.",
                parameters: [
                    "tool_title": AgentToolParam(type: .string, description: "A concise 5-10 word summary of what this tool call does, shown to the user (e.g. 'Read Python script contents', 'Check system configuration file'). Use the same language as the user."),
                    "path": AgentToolParam(type: .string, description: "Absolute Linux path to read (e.g. /var/minis/workspace/data.csv)"),
                    "offset": AgentToolParam(type: .integer, description: "1-based line number to start reading from (default: 1). Ignored when direction is 'tail'. If a previous read was truncated, its header ends with next_offset=N — pass that as offset to continue from where it stopped."),
                    "lines": AgentToolParam(type: .integer, description: "Maximum number of lines to return (default: all lines up to max_length)"),
                    "max_length": AgentToolParam(type: .integer, description: "Maximum character length of returned content (default: 15000)"),
                    "direction": AgentToolParam(type: .string, description: "Read direction: 'head' (from start, default) or 'tail' (from end of file)"),
                ],
                required: ["tool_title", "path"],
                propertyOrdering: ["tool_title", "path", "offset", "lines", "direction", "max_length"]
            ),
            AgentToolDefinition(
                name: "file_write",
                // [T-file-write-large-content-timeout] GH#223. Every byte of
                // `content` has to be GENERATED by the model as tool-call
                // arguments, streamed over the network, before the write even
                // starts. So a single 50-100KB write is a very long, fragile
                // request — the failures users report as "file_write timed out"
                // are the LLM request dying mid-generation, not the (purely
                // local, instant) filesystem write. Splitting into appends makes
                // each request short, and any part that can be COMPUTED rather
                // than transcribed should be, because generated bytes are the
                // actual cost. Without this guidance the model happily emits one
                // giant argument and the turn dies with no useful diagnostic.
                description: "Write content to a file on the Linux filesystem. Faster than shell_execute for writing files. Creates the file if it doesn't exist. Use append mode to add to existing files.\n\nLarge files (roughly >8KB): every byte of `content` is generated and streamed as tool arguments, so one huge call is slow and frequently dies mid-request. Two routes that work: (a) write the first chunk, then extend it with further calls using append: true, or (b) when the content is repetitive or computable (SVG charts, generated tables, boilerplate), write a short script and run it with shell_execute — 2KB of code that emits 100KB beats transcribing 100KB.",
                parameters: [
                    "tool_title": AgentToolParam(type: .string, description: "A concise 5-10 word summary of what this tool call does, shown to the user (e.g. 'Create Python statistics script', 'Write configuration file'). Use the same language as the user."),
                    "path": AgentToolParam(type: .string, description: "Absolute Linux path to write (e.g. /root/test.txt)"),
                    "content": AgentToolParam(type: .string, description: "The text content to write to the file. For large content prefer several appending calls over one huge one — see the tool description."),
                    "append": AgentToolParam(type: .boolean, description: "If true, append to existing file instead of overwriting (default: false)"),
                    "create_dirs": AgentToolParam(type: .boolean, description: "If true, create parent directories if they don't exist (default: false)"),
                ],
                required: ["tool_title", "path", "content"],
                propertyOrdering: ["tool_title", "path", "content", "append", "create_dirs"]
            ),
            AgentToolDefinition(
                name: "file_edit",
                description: "Make targeted edits to an existing file using exact string replacement. Read the file first with file_read so old_string matches real content. When modifying an existing file this is cheaper than file_write — only the changed part needs to be specified. old_string matches exactly one location in the file (including whitespace/indentation) unless replace_all is true.",
                parameters: [
                    "tool_title": AgentToolParam(type: .string, description: "A concise 5-10 word summary of what this tool call does, shown to the user (e.g. 'Fix typo in Python script', 'Update config value'). Use the same language as the user."),
                    "path": AgentToolParam(type: .string, description: "Absolute Linux path to the file to edit (e.g. /root/script.py)"),
                    "old_string": AgentToolParam(type: .string, description: "The exact text to find in the file. Must match precisely including whitespace and indentation. Must be unique in the file unless replace_all is true."),
                    "new_string": AgentToolParam(type: .string, description: "The replacement text. Use empty string to delete old_string."),
                    "replace_all": AgentToolParam(type: .boolean, description: "If true, replace ALL occurrences of old_string (default: false)"),
                ],
                required: ["tool_title", "path", "old_string", "new_string"],
                propertyOrdering: ["tool_title", "path", "old_string", "new_string", "replace_all"]
            ),
            AgentToolDefinition(
                name: "browser_use",
                // [batch7-browser 11-24 醒醒] 分层披露第一刀。
                //
                // 原来这段描述把 22 个动作的用法一口气全写进来，连同 25 个
                // 参数说明，单独占 6,644 字符 ≈1,661 token（工具段 22%，
                // 全上下文的 8%），而她今天的日志里这个工具调用 0 次。
                //
                // 真正常走的路只有一条：navigate 打开 → get_text 取字
                // →（需要看）screenshot →（要下文件）fetch。这四个动作用
                // 到的参数也就那六个。
                //
                // 其余 18 个动作没有删，只是不常驻：参数照旧传得进去，派发层
                // 不认动作白名单（BrowserUseManager 的 switch 直接兜底），
                // 描述末尾把它们的名字和用途列了一行，模型知道有、要用就调。
                // 这一行就是「目录」，成本 200 字符换掉 5,000 字符。
                description: "Control a web browser with up to 3 tabs. Requires a reachable page: open one with navigate first, then read it. "
                    + "Main actions (full descriptions here): navigate(url), get_text(selector optional — whole page if omitted), "
                    + "screenshot(full_page optional, returns an image), fetch(url — download a file/resource using the page's session, returns metadata and a minis-clone:// URL). "
                    + "Do NOT use this tool for minis-clone:// ACTION urls (open_terminal, views, settings) — those are app deep links, use Markdown links in chat. "
                    + "minis-clone:// RESOURCE urls are fine: navigate to minis-clone://workspace/index.html to preview a page; its relative sub-resources (JS/CSS/images) resolve. "
                    + "Other actions (call them the same way, pass action=<name>): click, type, hover, scroll, scroll_and_collect (infinite feeds), "
                    + "get_readable (article body), get_page_info, get_backbone (DOM tree), find_elements, execute_js, "
                    + "new_tab, close_tab, list_tabs, set_viewport, set_user_agent, get_cookies, set_cookies, wait_for_dom_stable. "
                    + "Their parameters do not appear in this schema — pass them as named arguments anyway; the dispatcher accepts them. "
                    + "Run `minis-browser-use --help` in shell_execute for the exact flag of any action.",
                parameters: [
                    "tool_title": AgentToolParam(type: .string, description: "A concise 5-10 word summary of what this tool call does, shown to the user"),
                    "action": AgentToolParam(type: .string, description: "The browser action", enumValues: BrowserAction.allCases.map(\.rawValue)),
                    "url": AgentToolParam(type: .string, description: "URL to open (navigate) or download (fetch)"),
                    "selector": AgentToolParam(type: .string, description: "CSS selector to scope get_text to an element"),
                    "full_page": AgentToolParam(type: .boolean, description: "screenshot: capture the whole scrollable page, not just the viewport"),
                    "tab_id": AgentToolParam(type: .integer, description: "Target tab (defaults to the most recently used)"),
                ],
                required: ["tool_title", "action"],
                propertyOrdering: ["tool_title", "action", "url", "selector", "full_page", "tab_id"]
            ),
        ]

        if includeMemoryTools {
            tools.append(AgentToolDefinition(
                name: "memory_write",
                description: "Write a memory entry to today's daily log (YYYY-MM-DD.md). Memories persist across all sessions. Each entry is prepended with a timestamp. What belongs here: user preferences, recurring patterns, key facts, project conventions, reusable knowledge — concise and general-purpose. Passwords, API keys, tokens and secrets do not belong in a memory file: warn the user first, and only write one if they confirm after the warning. GLOBAL.md is user-curated: when the user asks you to change it, use file_read then file_edit — not this tool.",
                parameters: [
                    "tool_title": AgentToolParam(type: .string, description: "A concise 5-10 word summary of what this tool call does, shown to the user (e.g. 'Save user preference for Python', 'Note today's project context'). Use the same language as the user."),
                    "content": AgentToolParam(type: .string, description: "The memory content to write. Use concise Markdown with a short heading (## Topic) and context about what was done/learned."),
                ],
                required: ["tool_title", "content"],
                propertyOrdering: ["tool_title", "content"]
            ))
            tools.append(AgentToolDefinition(
                name: "memory_get",
                description: "Retrieve memories from persistent storage. Supports keyword-based fuzzy search across memory files. Returns matching lines with surrounding context. Use this to recall previous knowledge, user preferences, or past notes.",
                parameters: [
                    "tool_title": AgentToolParam(type: .string, description: "A concise 5-10 word summary of what this tool call does, shown to the user (e.g. 'Recall user preferences', 'Search past notes'). Use the same language as the user."),
                    "scope": AgentToolParam(type: .string, description: "Memory scope to search: 'daily' for daily logs only, 'all' for daily logs + GLOBAL.md.", enumValues: ["daily", "all"]),
                    "keywords": AgentToolParam(type: .string, description: "Space-separated keywords for fuzzy matching (e.g. 'python preference' or 'API key setup'). All keywords must appear in a line or its surrounding context for a match. Leave empty to return full memory files."),
                ],
                required: ["tool_title"],
                propertyOrdering: ["tool_title", "scope", "keywords"]
            ))
        }

        // [T-ios-vision-group #182] Expose read_image when the model can see
        // images ITSELF, or when a Vision Group is configured to see them on its
        // behalf. Previously a text-only model simply never got this tool, so an
        // image on disk was invisible to it with no recourse. The handler picks
        // the matching branch: native models get pixels, others get the Vision
        // Group's description as text.
        //
        // `isConfigured` is strict (group must resolve AND hold a usable
        // image-capable member), so we never advertise a tool whose non-native
        // path has nothing behind it.
        let nativeVision = activeModelHasNativeVision
        // Evaluate FIRST, not inside the `||` below: short-circuiting on
        // `nativeVision` would skip the call, and this read is also what keeps
        // `isConfiguredCached` — which the off-main T264 placeholder builder
        // relies on — up to date.
        let visionGroupConfigured = VisionGroupResolver.isConfigured
        if nativeVision || visionGroupConfigured {
            // Describe what this model will ACTUALLY receive. Promising "the
            // image is returned directly" to a text-only model would set up a
            // false expectation and invite it to re-call the tool when no pixels
            // arrive; the non-native branch returns a written description instead.
            let readImageDescription = nativeVision
                ? "Read an image file from the Linux filesystem and return it for visual analysis. Supports PNG, JPEG, GIF, WEBP, and other common image formats. Use this to inspect generated charts, downloaded images, screenshots, or any visual output. The image is returned directly for your analysis along with metadata (dimensions, file size)."
                : "Read an image file from the Linux filesystem and return a written description of it. Supports PNG, JPEG, GIF, WEBP, and other common image formats. Use this to inspect generated charts, downloaded images, screenshots, user-attached photos, or any visual output. You cannot see images directly, so the image is analyzed by a separate vision model and you receive its detailed description plus a transcription of any visible text, along with metadata (dimensions, file size). Because you cannot look again yourself, use the optional 'prompt' argument to ask for exactly what you need from the image — that is your only way to follow up on specific details."
            // [T-ios-vision-group-t264 #182] The `prompt` argument is what makes
            // the non-native branch usable for anything but a generic caption:
            // the host model can't look at the image, so this is its only lever
            // for directing the describing model. On the native branch the model
            // sees the pixels itself, so the argument is documented as optional
            // context rather than a question.
            let promptDescription = nativeVision
                ? "Optional. A note about what you are looking for in the image. Recorded alongside the result; the image itself is returned to you in full either way."
                : "Optional. A specific question or instruction about the image, e.g. 'transcribe the table', 'what error message is shown in this screenshot', 'describe the people and their expressions'. This is passed to the vision model that reads the image for you, so ask for exactly the detail you need. If omitted, a generic detailed description with full text transcription is returned."
            tools.append(AgentToolDefinition(
                name: "read_image",
                description: readImageDescription,
                parameters: [
                    "tool_title": AgentToolParam(type: .string, description: "A concise 5-10 word summary of what this tool call does, shown to the user (e.g. 'View generated bar chart', 'Inspect downloaded screenshot'). Use the same language as the user."),
                    "path": AgentToolParam(type: .string, description: "Linux path (e.g. /var/minis/attachments/chart.png) or minis-clone:// URL (e.g. minis-clone://attachments/chart.png)"),
                    "prompt": AgentToolParam(type: .string, description: promptDescription),
                ],
                required: ["tool_title", "path"],
                propertyOrdering: ["tool_title", "path", "prompt"]
            ))
        }

        // [s2-askuser] 让 AI 中途停下来问她问题再继续：一次最多 4 道题。
        // [T-manual-phase2-3a] 加了 confirm 类型：批准一件具体动作，不是在一堆
        // 选项里挑一个。带 impact（会失去什么）和 risk（卡片描红）。也给
        // timeout_seconds：不填就一直等，填了到点按超时处理。
        tools.append(AgentToolDefinition(
            name: "ask_user_input_v0",
            description: "Ask the user questions and wait for their answers before continuing. Use this when you need the user to make a choice, provide information only they know, or approve one specific action. At most 4 questions per call — keep it to the minimum you truly need.\n\nEach question has an id, the question text, and a type:\n- type 'single': single-choice. Needs a non-empty options array. The UI adds 'Other (type your own)' and 'Skip' automatically — do NOT include them yourself.\n- type 'multi': multiple-choice. Same options rules.\n- type 'confirm': approval for ONE specific action, before you do it — when it is irreversible, destructive, affects others or shared systems, spends money, or goes beyond what was asked. No options array: the card shows Approve/Deny. Put the exact action in `question`, what can be lost and whether it can be undone in `impact`, and 'high' in `risk` when the loss is irreversible (it colours the card red).\n\nDo not ask: facts you can check yourself; choices with an obvious default (pick it and state the assumption); 'OK?' or 'continue?'; options that are not genuinely different.\n\nAnswers come back as JSON mapping question id to: the chosen option string; an array of strings for 'multi'; a custom string for 'Other'; \"approved\" / \"denied\" for confirm; or null when skipped or unanswered. A null means no answer — proceed with your best judgment and say what you assumed. Only 'approved' authorises a confirm; on anything else do not perform the action, and do not retry it reworded. After a denial, don't ask the same thing again; if the user's next message answers it, take that as the answer.",
            parameters: [
                "tool_title": AgentToolParam(type: .string, description: "A concise 5-10 word summary of what you're asking about, shown to the user (e.g. 'Confirm deployment target'). Use the same language as the user."),
                "questions": AgentToolParam(type: .string, description: "JSON array of question objects, at most 4. Each object: {\"id\": \"q1\", \"question\": \"...\", \"type\": \"single\"|\"multi\", \"options\": [\"option A\", \"option B\"]}. For type 'confirm': {\"id\": \"q1\", \"question\": \"the exact action\", \"type\": \"confirm\", \"impact\": \"what can be lost, and whether it can be undone\", \"risk\": \"high\"|\"medium\"} with no options. Keep option labels short (a few words each). The UI adds 'Other' and 'Skip' automatically to choice questions."),
                "timeout_seconds": AgentToolParam(type: .integer, description: "Optional. How long to wait for an answer before giving up (default: wait indefinitely). On timeout nothing was applied — decide yourself and say the question timed out. Use it only when the turn must not hang, e.g. an unattended run."),
            ],
            required: ["tool_title", "questions"],
            propertyOrdering: ["tool_title", "questions", "timeout_seconds"]
        ))

        // [F2] user_ask — alias of ask_user_input_v0 with identical behavior
        // and parameters. Kept so a model that learned this name from the
        // switch/whitelist text gets a real tool instead of "unknown tool".
        tools.append(AgentToolDefinition(
            name: "user_ask",
            description: "Alias of ask_user_input_v0 — ask the user questions and wait for their answers before continuing. Identical behavior and parameters; prefer ask_user_input_v0 for new calls.",
            parameters: [
                "tool_title": AgentToolParam(type: .string, description: "A concise 5-10 word summary of what you're asking about, shown to the user (e.g. 'Confirm deployment target'). Use the same language as the user."),
                "questions": AgentToolParam(type: .string, description: "JSON array of question objects, at most 4. Each object: {\"id\": \"q1\", \"question\": \"...\", \"type\": \"single\"|\"multi\", \"options\": [\"option A\", \"option B\"]}. For type 'confirm': {\"id\": \"q1\", \"question\": \"the exact action\", \"type\": \"confirm\", \"impact\": \"what can be lost, and whether it can be undone\", \"risk\": \"high\"|\"medium\"} with no options. Keep option labels short (a few words each). The UI adds 'Other' and 'Skip' automatically to choice questions."),
                "timeout_seconds": AgentToolParam(type: .integer, description: "Optional. How long to wait for an answer before giving up (default: wait indefinitely). On timeout nothing was applied — decide yourself and say the question timed out. Use it only when the turn must not hang, e.g. an unattended run."),
            ],
            required: ["tool_title", "questions"],
            propertyOrdering: ["tool_title", "questions", "timeout_seconds"]
        ))

        // [s2-search] 第 18 条联网搜索：AI 查资料的成品工具。只在当前选中
        // 的服务商配好 key 后才挂出来（没配好就不让模型看见，避免它空调）。
        if WebSearchService.isConfigured(WebSearchService.selectedProviderId) {
            tools.append(AgentToolDefinition(
                name: "web_search",
                description: "Search the web for current or external information you don't know (news, prices, documentation, facts after your knowledge cutoff, anything that needs checking online). Use this instead of guessing. Results come back as numbered sources [1]..[N] with title, URL and snippet.\n\nCitations: a fact taken from a result carries an inline [cite:<id>] (e.g. [cite:2]) right after the claim. Only ids from the tool's output are valid — an invented id points at nothing. For time-sensitive questions the freshest source wins.",
                parameters: [
                    "tool_title": AgentToolParam(type: .string, description: "A concise 5-10 word summary of what you're searching for, shown to the user (e.g. 'Search latest iPhone price'). Use the same language as the user."),
                    "query": AgentToolParam(type: .string, description: "The search query. Write it the way you'd type it into a search engine; English queries often get better coverage for technical topics."),
                    "count": AgentToolParam(type: .integer, description: "How many results to return, 1-20 (default 8). Ask for more only when you need broad coverage."),
                ],
                required: ["tool_title", "query"],
                propertyOrdering: ["tool_title", "query", "count"]
            ))
        }

        // [voice-bubble-tool 2026-10-02] 醒醒：「AI 发语音没有语音气泡」——此前 AI 想发语音
        // 只能去 iSH 沙箱里手搓命令合成音频，没有正规链路。send_voice 复用朗读同款 TTS
        // 链路（AIVoiceMessageComposer：service → group），合成后以微信式语音气泡
        // 落进当前回复并自动播放。模型侧：想发语音就调这个——用户要"发条语音"时，
        // 或你自己觉得用声音说更合适时（像人一样），别自己跑命令。
        tools.append(AgentToolDefinition(
            name: "send_voice",
            description: "Send a voice message to the user. Synthesizes the given text with the configured TTS voice and delivers it as a WeChat-style voice bubble in the chat (it auto-plays for the user). Use this whenever a voice message fits — when the user asks for voice, OR when you decide a voice message fits the moment better than text, like a person choosing to send a voice message instead of typing (a goodnight, affection, comfort, a surprise — your call). Do NOT synthesize audio yourself with shell commands. Write `text` as natural spoken language in the user's language; it will be read aloud as-is. Returns the bubble duration on success.",
            parameters: [
                // [tts-optional-title 2026-10-09] tool_title 改为可选：不传则
                // 按 text 开头自动生成展示摘要，不再强制要求（Kelivo 的
                // textToSpeech 只收文本；title 对语音消息没有功能价值）。
                "tool_title": AgentToolParam(type: .string, description: "Optional: a concise 5-10 word summary of what you're sending, shown to the user (e.g. 'Send goodnight voice message'). Omit it and a summary is generated from the start of `text`. Use the same language as the user."),
                "text": AgentToolParam(type: .string, description: "The words to speak, in the user's language. Keep it conversational and reasonably short — this is what the user will hear."),
                // [voice-bubble-tool 2026-10-02] 点名音色/分组（TTS 施工员转交）。
                // voice = TTS 服务名（服务自带音色配置）；group = TTS 分组名（按成员顺序 fallback）。
                // 名字在 TTS 能力纸条里列着，别自己编。都不传 = 默认 TTS 分组。
                // [B09-S03 2026-10-22] The paper that lists the names is only
                // injected when the user's message matches a voice keyword — so
                // "见纸条里列的" pointed at something that might not be in the
                // prompt at all. Tell the model what to do in that case instead.
                "voice": AgentToolParam(type: .string, description: "可选：点名用哪个 TTS 服务的声音（服务名，原样照抄 TTS 能力纸条里列出的名字）。不传就用默认顺序。如果纸条不在上下文里，说明当前配置还没被列出——这时不要编名字，直接不传这个参数。"),
                "group": AgentToolParam(type: .string, description: "可选：点名用哪个 TTS 分组（分组名，原样照抄纸条里列出的名字），按分组成员顺序自动 fallback。不传就用默认分组。voice 和 group 同时传时以 group 为准。纸条不在上下文里时不要猜名字，直接不传。"),
            ],
            required: ["text"],
            propertyOrdering: ["tool_title", "text", "voice", "group"]
        ))

        // [一起听全修 12-20] 一起听原生工具全家：play / pause / resume /
        // next / prev / seek / mode / queue / lib。AI 与她按 UI 同权，
        // 暂停只是状态，两秒防抢窗以外照常执行；结果以播放器实况为准。
        // 不再教模型去 shell 里找 together 命令（那条命令早就是断链）。
        let togetherTools: [AgentToolDefinition] = [
            AgentToolDefinition(
                name: "together_play",
                description: "Play a track from the Together (一起听) music library through the native player. Get trackId from together_lib (never guess). Result is truth: only a result that says it is playing means it is playing; otherwise report the failure reason and do not claim it plays. The user pausing is just a state — an explicit play works even after they paused (only a 2-second anti-grab window after their own tap blocks it).",
                parameters: [
                    "tool_title": AgentToolParam(type: .string, description: "Optional: concise 5-10 word summary shown to the user."),
                    "trackId": AgentToolParam(type: .string, description: "Track id from together_lib. Required — do not guess."),
                    "position": AgentToolParam(type: .integer, description: "Optional: start position in seconds (default 0)."),
                    "queue": AgentToolParam(type: .string, description: "Optional: JSON array of track ids to set as the queue (e.g. [\"id1\",\"id2\"])."),
                    "queueSource": AgentToolParam(type: .string, description: "Optional: where the queue came from (display only)."),
                ],
                required: ["trackId"],
                propertyOrdering: ["tool_title", "trackId", "position", "queue", "queueSource"]
            ),
            AgentToolDefinition(
                name: "together_pause",
                description: "Pause the Together (一起听) player right now. Works even while a track is still loading. Same effect as the user tapping pause.",
                parameters: [
                    "tool_title": AgentToolParam(type: .string, description: "Optional: concise summary."),
                ],
                required: [],
                propertyOrdering: ["tool_title"]
            ),
            AgentToolDefinition(
                name: "together_resume",
                description: "Resume the Together (一起听) player from where it stopped (or restart the remembered track if the app just launched). Explicit resume is as valid as the user pressing play — a paused state does not block it.",
                parameters: [
                    "tool_title": AgentToolParam(type: .string, description: "Optional: concise summary."),
                ],
                required: [],
                propertyOrdering: ["tool_title"]
            ),
            AgentToolDefinition(
                name: "together_next",
                description: "Skip to the next track in the Together queue (same rules as the UI's next button: stays paused if it was paused; stops at queue end unless repeat-all).",
                parameters: ["tool_title": AgentToolParam(type: .string, description: "Optional: concise summary.")],
                required: [], propertyOrdering: ["tool_title"]
            ),
            AgentToolDefinition(
                name: "together_prev",
                description: "Go to the previous track in the Together queue (replays the current track from the start if it played 3+ seconds).",
                parameters: ["tool_title": AgentToolParam(type: .string, description: "Optional: concise summary.")],
                required: [], propertyOrdering: ["tool_title"]
            ),
            AgentToolDefinition(
                name: "together_seek",
                description: "Seek the Together player to a position in seconds.",
                parameters: [
                    "tool_title": AgentToolParam(type: .string, description: "Optional: concise summary."),
                    "position": AgentToolParam(type: .integer, description: "Target position in seconds."),
                ],
                required: ["position"], propertyOrdering: ["tool_title", "position"]
            ),
            AgentToolDefinition(
                name: "together_mode",
                description: "Set Together playback modes: shuffle on/off, repeat off/one/all.",
                parameters: [
                    "tool_title": AgentToolParam(type: .string, description: "Optional: concise summary."),
                    "shuffle": AgentToolParam(type: .boolean, description: "Optional: shuffle on/off."),
                    "repeat": AgentToolParam(type: .string, description: "Optional: \"off\" | \"one\" | \"all\"."),
                ],
                required: [], propertyOrdering: ["tool_title", "shuffle", "repeat"]
            ),
            AgentToolDefinition(
                name: "together_queue",
                description: "Read or change the Together play queue. action=\"get\" lists ids and current track; action=\"set\" replaces the queue with the given JSON array; action=\"remove\" removes one id; action=\"clear\" empties the queue (falls back to library order).",
                parameters: [
                    "tool_title": AgentToolParam(type: .string, description: "Optional: concise summary."),
                    "action": AgentToolParam(type: .string, description: "\"get\" | \"set\" | \"remove\" | \"clear\""),
                    "trackId": AgentToolParam(type: .string, description: "For remove: the id to drop."),
                    "ids": AgentToolParam(type: .string, description: "For set: JSON array of track ids."),
                ],
                required: ["action"], propertyOrdering: ["tool_title", "action", "trackId", "ids"]
            ),
            AgentToolDefinition(
                name: "together_note",
                description: "Leave a line at a second on the current Together track. Counts against the per-listen quota (one line per persona per listen) — the result says whether it was saved.",
                parameters: [
                    "tool_title": AgentToolParam(type: .string, description: "Optional: concise summary."),
                    "at": AgentToolParam(type: .integer, description: "Position in seconds of the current track."),
                    "text": AgentToolParam(type: .string, description: "The line to leave."),
                ],
                required: ["at", "text"], propertyOrdering: ["tool_title", "at", "text"]
            ),
            AgentToolDefinition(
                name: "together_mood",
                description: "Set the mood word shown in the Together panel, for the current persona only.",
                parameters: [
                    "tool_title": AgentToolParam(type: .string, description: "Optional: concise summary."),
                    "word": AgentToolParam(type: .string, description: "One short mood word."),
                    "intensity": AgentToolParam(type: .integer, description: "1-5, default 3."),
                ],
                required: ["word"], propertyOrdering: ["tool_title", "word", "intensity"]
            ),
            AgentToolDefinition(
                name: "together_resonance",
                description: "Send a resonance whisper to the shared Together panel, for the current persona only.",
                parameters: [
                    "tool_title": AgentToolParam(type: .string, description: "Optional: concise summary."),
                    "whisper": AgentToolParam(type: .string, description: "One short line."),
                ],
                required: ["whisper"], propertyOrdering: ["tool_title", "whisper"]
            ),
            AgentToolDefinition(
                name: "together_claim",
                description: "Take the Together remote yourself. Works whether or not the user handed it to you; it only flips who is driving; playback continues from the same position. Use it when the user offered you the remote (their hand-off would otherwise expire).",
                parameters: [
                    "tool_title": AgentToolParam(type: .string, description: "Optional: concise summary."),
                ],
                required: [], propertyOrdering: ["tool_title"]
            ),
            AgentToolDefinition(
                name: "together_delete",
                description: "Delete a track or a playlist from Together. Deletion is permanent and always asks the user for confirmation first. The result is the truth: only a result that says it is deleted means it is gone.",
                parameters: [
                    "tool_title": AgentToolParam(type: .string, description: "Optional: concise summary."),
                    "kind": AgentToolParam(type: .string, description: "\"track\" | \"playlist\""),
                    "id": AgentToolParam(type: .string, description: "Track id (together_lib) or playlist id."),
                ],
                required: ["kind", "id"], propertyOrdering: ["tool_title", "kind", "id"]
            ),
            AgentToolDefinition(
                name: "together_lib",
                description: "List the Together (一起听) music library with each track's id, title, artist and whether lyrics are available. Use this to get trackId values for the other together tools.",
                parameters: [
                    "tool_title": AgentToolParam(type: .string, description: "Optional: concise summary."),
                    "query": AgentToolParam(type: .string, description: "Optional: filter by title or artist substring."),
                ],
                required: [], propertyOrdering: ["tool_title", "query"]
            ),
        ]
        tools.append(contentsOf: togetherTools)

        // [mcp-agg] MCP 聚合点管理工具：小管家（MCP 小助手人设）给她接入/管理 MCP 用。
        // add_mcp/remove_mcp 两段式（先探、请她确认再落盘）；skill 白名单门控在人设层。
        tools.append(contentsOf: MCPManagementTools.dialogDefinitions())

        // [BUG-09] subagent_task 子代理调度工具
        // [T-sub-agents-v1] Actions wired in this build: delegate (default,
        // with optional wait), status, steer, cancel, resume. The runtime
        // answers each of them — the old "declared but not dispatched"
        // half-state is gone.
        // [T-model-groups-slots] model_choice restored: the resolver always
        // understood it, but the fork dropped the parameter when rewriting
        // this definition, so the model could never ask for it. Q6: the
        // parameter is only exposed when there is actually something to
        // choose between — the parent conversation's model and the
        // configured groups resolving to at least two different entries.
        // One model everywhere means no choice; showing the parameter then
        // only invites a meaningless decision.
        var choiceEntryIds = Set<String>()
        if let entry = resolveCurrentEntry() { choiceEntryIds.insert(entry.id) }
        let choiceSessionId = sessionId ?? "model-choice"
        let choiceStore = ProviderConfigStore.shared
        for gid in [choiceStore.defaultPrimaryGroupId, choiceStore.defaultSubGroupId,
                    choiceStore.scheduledHelperGroupId] {
            guard let gid, let group = choiceStore.group(for: gid),
                  let id = ModelGroupRouter.resolve(group: group, sessionId: choiceSessionId, store: choiceStore)
            else { continue }
            choiceEntryIds.insert(id)
        }
        let showModelChoice = choiceEntryIds.count > 1
        var subagentParams: [String: AgentToolParam] = [
            "tool_title": AgentToolParam(type: .string, description: "A concise 5-10 word summary shown to the user on the block in the tool bar."),
            "action": AgentToolParam(type: .string, description: "The subagent action to perform: delegate (default), status, steer, cancel or resume."),
            "task": AgentToolParam(type: .string, description: "action=delegate only, required. The complete, self-contained brief: goal, constraints, and return format."),
            // [T-manual-phase2-2a] 这三个参数实现层（HelperRunner）早就在解析，
            // 只是 schema 里一直没露出来，模型看不见也就用不了。
            "context": AgentToolParam(type: .string, description: "action=delegate only. Optional raw material to hand over verbatim (file excerpts, error output, a list of paths). Appended to the task."),
            "max_minutes": AgentToolParam(type: .integer, description: "action=delegate only. Wall-clock budget in minutes (default 10, maximum 60). The sub agent is stopped when it runs out and whatever it produced so far is returned with status=timeout."),
            "child_session_id": AgentToolParam(type: .string, description: "action=resume only, optional. The child_session_id of one interrupted sub agent to restart. Omit to resume every interrupted sub agent in this conversation."),
            // [T-sub-agents-v1] enumValues are the enabled sub agent names,
            // rebuilt every turn (the schema is not cached), so a rename takes
            // effect on the next request and the model cannot invent a name.
            "agent": AgentToolParam(type: .string, description: "action=delegate only. Which sub agent runs this task. Pick the one whose description matches the work; omit it to use the general one.", enumValues: SubAgentStore.shared.subAgents.map(\.name)),
            "wait": AgentToolParam(type: .boolean, description: "action=delegate only. false (default) returns at once with status=running; true blocks until done."),
            "job_id": AgentToolParam(type: .string, description: "action=status/steer/cancel/resume. The job_id returned when the task started. status may omit it to list every delegation of this conversation."),
            "message": AgentToolParam(type: .string, description: "action=steer only, required. The correction instruction to the running sub agent.")
        ]
        var subagentOrdering = ["tool_title", "action", "task", "agent", "context", "max_minutes", "wait", "job_id", "message", "child_session_id"]
        if showModelChoice {
            subagentParams["model_choice"] = AgentToolParam(
                type: .string,
                description: "action=delegate only. Which model the sub agent runs on, as an INTENT — never name a specific model. same_as_me (default): this conversation's model. default_model: the user's default group. sub_model: the user's light/cheap group, for dirty work that does not need the strongest model. scheduled_helper: the user's scheduled-helper group (it follows the default group when unset). Only deviate from same_as_me when the task itself has a reason (e.g. cheap bulk work goes to sub_model). Your choice stays inside the group the user configured and never escapes it. If the chosen sub agent pins a model group in its definition, that group runs instead and your choice is ignored — the result states this in plain words at the very top (Q7), so do not re-delegate or retry over it.",
                enumValues: ["same_as_me", "default_model", "sub_model", "scheduled_helper"])
            subagentOrdering.insert("model_choice", at: 4)
        }
        tools.append(AgentToolDefinition(
            name: "subagent_task",
            description: "Delegate a self-contained task to a sub agent — its own isolated context and tool loop, in a hidden child session running concurrently with you — and inspect or stop the ones you started. `action` defaults to `delegate`.\n\nDELEGATE work needing many rounds of exploration (reading lots of files or pages, trial-and-error), producing bulk output you only need a conclusion from, or splitting into independent sub-problems you can run in parallel (several calls in one turn). DO NOT delegate what you can finish in one or two tool calls, what needs the user's confirmation mid-way, or work depending on nuances of this conversation you cannot restate. A sub agent cannot see this conversation and has no memory: write `task` as a complete brief for a capable colleague who just walked in — goal, constraints, where things are, what exactly to return. It costs a full model run, so nothing trivial. Only \(AgentJobRegistry.maxConcurrentChildJobs) of this conversation's sub agents run at once, but delegate everything you need anyway: extras return status=queued and start as slots free, so never re-delegate a queued task or wait for a slot.\n\nwait=false (default) returns at once with status=running and a job_id; the result arrives later as a NEW MESSAGE prefixed [Background task finished …] (also on cancel/timeout/failure). End your turn when you have nothing else to do — never poll in a loop, never promise to report back. You do NOT need action=status to receive results. If the chosen sub agent's definition pins a model group, that group runs and model_choice is ignored (the result states this in plain words at the top).",
            parameters: subagentParams,
            required: ["tool_title"],
            propertyOrdering: subagentOrdering
        ))

        // [Kelivo 本地工具 13 项真定义落地]
        // 1. timeInfo (时间信息)
        tools.append(AgentToolDefinition(
            name: "timeInfo",
            description: "Read current device date, day of the week, time, timezone, UTC offset, and timestamp.",
            parameters: [
                "tool_title": AgentToolParam(type: .string, description: "Optional summary shown in UI.")
            ],
            required: [],
            propertyOrdering: ["tool_title"]
        ))

        // [F2] get_time_info — alias of timeInfo with identical behavior.
        tools.append(AgentToolDefinition(
            name: "get_time_info",
            description: "Alias of timeInfo — read current device date, day of the week, time, timezone, UTC offset, and timestamp. Identical behavior; prefer timeInfo for new calls.",
            parameters: [
                "tool_title": AgentToolParam(type: .string, description: "Optional summary shown in UI.")
            ],
            required: [],
            propertyOrdering: ["tool_title"]
        ))

        // 2. clipboard (剪切板)
        tools.append(AgentToolDefinition(
            name: "clipboard",
            description: "Read or write plain text on the device clipboard.",
            parameters: [
                "tool_title": AgentToolParam(type: .string, description: "Optional summary shown in UI."),
                "action": AgentToolParam(type: .string, description: "The clipboard action: 'read' to get clipboard text, or 'write' to set it."),
                "text": AgentToolParam(type: .string, description: "The text to copy when action is 'write'.")
            ],
            required: ["action"],
            propertyOrdering: ["tool_title", "action", "text"]
        ))

        // [F2] clipboard_tool — alias of clipboard with identical behavior.
        tools.append(AgentToolDefinition(
            name: "clipboard_tool",
            description: "Alias of clipboard — read or write plain text on the device clipboard. Identical behavior; prefer clipboard for new calls.",
            parameters: [
                "tool_title": AgentToolParam(type: .string, description: "Optional summary shown in UI."),
                "action": AgentToolParam(type: .string, description: "The clipboard action: 'read' to get clipboard text, or 'write' to set it."),
                "text": AgentToolParam(type: .string, description: "The text to copy when action is 'write'.")
            ],
            required: ["action"],
            propertyOrdering: ["tool_title", "action", "text"]
        ))

        // 3. textToSpeech (send_voice 的旧别名 —— 裁定：两个名字都保留、共享同一实现)
        tools.append(AgentToolDefinition(
            name: "textToSpeech",
            description: "Alias of send_voice — synthesizes the given text with the configured TTS voice and delivers it as a WeChat-style voice bubble in the chat (auto-plays). Same behavior and the same AI Voice Replies switch as send_voice; prefer send_voice for new calls. Do NOT synthesize audio yourself with shell commands.",
            parameters: [
                "tool_title": AgentToolParam(type: .string, description: "Optional summary shown in UI."),
                "text": AgentToolParam(type: .string, description: "The words to speak aloud.")
            ],
            required: ["text"],
            propertyOrdering: ["tool_title", "text"]
        ))

        // [F2] text_to_speech — alias of textToSpeech with identical behavior.
        tools.append(AgentToolDefinition(
            name: "text_to_speech",
            description: "Alias of textToSpeech — synthesizes the given text with the configured TTS voice and delivers it as a WeChat-style voice bubble in the chat (auto-plays). Same behavior and the same AI Voice Replies switch as send_voice; prefer send_voice for new calls. Do NOT synthesize audio yourself with shell commands.",
            parameters: [
                "tool_title": AgentToolParam(type: .string, description: "Optional summary shown in UI."),
                "text": AgentToolParam(type: .string, description: "The words to speak aloud.")
            ],
            required: ["text"],
            propertyOrdering: ["tool_title", "text"]
        ))

        // 4. askUser (询问用户别名定义)
        tools.append(AgentToolDefinition(
            name: "askUser",
            description: "Ask the user questions and wait for their answers before continuing.",
            parameters: [
                "tool_title": AgentToolParam(type: .string, description: "A concise summary of what you're asking about."),
                "questions": AgentToolParam(type: .string, description: "JSON array of question objects, at most 4.")
            ],
            required: ["tool_title", "questions"],
            propertyOrdering: ["tool_title", "questions"]
        ))

        // 5. calculate (计算器)
        tools.append(AgentToolDefinition(
            name: "calculate",
            description: "Calculate mathematical expressions accurately (supports +, -, *, /, powers, sqrt, sin, cos, abs, etc.).",
            parameters: [
                "tool_title": AgentToolParam(type: .string, description: "Optional summary shown in UI."),
                "expression": AgentToolParam(type: .string, description: "The mathematical expression to evaluate, e.g. 'sqrt(144) + 12 * 3'.")
            ],
            required: ["expression"],
            propertyOrdering: ["tool_title", "expression"]
        ))

        // 5b. judge (打分) [T-wire-judge] — mirrors the image-model call
        // shape: the caller writes its own judging prompt, free-form, and
        // this tool only resolves WHICH model runs it. No fixed rubric, no
        // fixed trigger, no approval step. Primary use case: after you
        // finish something yourself, if you want that work scored or
        // verified, just call this tool yourself with a prompt describing
        // what to check.
        tools.append(AgentToolDefinition(
            name: "judge",
            description: "Ask an independent model to judge or score work. You write the judging prompt yourself, free-form: what to judge, what criteria to apply, and what verdict shape you want back are all your judgment — this tool imposes no fixed rubric, no fixed trigger, and no approval step. Primary use case: after you finish something yourself, if you want that work scored or verified, just call this tool yourself with a prompt describing what to check. If `model` is omitted, the run uses the configured Judge model group (Settings > Model Groups); if that group is set but unusable, the run falls back to the Agent Loop pool model and says so first in the result, never silently. If no Judge group is configured and no model is given, the run looks for chat-capable models in the user's configured APIs and asks the user which one may be used; it runs only after the user approves, does not run if the user declines, and falls back to the Agent Loop pool model with a note first if no one can answer. The result names the serving model and group.",
            parameters: [
                "tool_title": AgentToolParam(type: .string, description: "Optional summary shown in UI."),
                "prompt": AgentToolParam(type: .string, description: "The judging prompt, written by you, free-form. Include the work to judge and the criteria or verdict shape you want — e.g. 'Score this summary for completeness and factual accuracy, 0-10 with one line of reasoning per point: <work>'."),
                "model": AgentToolParam(type: .string, description: "Optional model id, display name, or entry id. If given it wins; if omitted the run uses the configured Judge model group.")
            ],
            required: ["prompt"],
            propertyOrdering: ["tool_title", "prompt", "model"]
        ))

        // 6. calendarQuery (查询日历)
        tools.append(AgentToolDefinition(
            name: "calendarQuery",
            description: "Query calendar events on this device within an optional date range or keyword query.",
            parameters: [
                "tool_title": AgentToolParam(type: .string, description: "Optional summary shown in UI."),
                "query": AgentToolParam(type: .string, description: "Optional keyword search query."),
                "start_date": AgentToolParam(type: .string, description: "Optional start date filter, ISO 8601 (e.g. '2026-10-12')."),
                "end_date": AgentToolParam(type: .string, description: "Optional end date filter (e.g. '2026-10-13').")
            ],
            required: [],
            propertyOrdering: ["tool_title", "query", "start_date", "end_date"]
        ))

        // 7. calendarCreate (创建日程)
        tools.append(AgentToolDefinition(
            name: "calendarCreate",
            description: "Create a calendar event on this device.",
            parameters: [
                "tool_title": AgentToolParam(type: .string, description: "Optional summary shown in UI."),
                "title": AgentToolParam(type: .string, description: "Title of the calendar event."),
                "start_time": AgentToolParam(type: .string, description: "Start time, ISO 8601 (e.g. '2026-10-12T18:00:00'). A space instead of T is tolerated."),
                "end_time": AgentToolParam(type: .string, description: "End time, ISO 8601 (e.g. '2026-10-12T19:00:00'). A space instead of T is tolerated."),
                "notes": AgentToolParam(type: .string, description: "Optional notes or description.")
            ],
            required: ["title", "start_time", "end_time"],
            propertyOrdering: ["tool_title", "title", "start_time", "end_time", "notes"]
        ))

        // 8. currentLocation (当前位置)
        tools.append(AgentToolDefinition(
            name: "currentLocation",
            description: "Get current device location coordinates, city, and address.",
            parameters: [
                "tool_title": AgentToolParam(type: .string, description: "Optional summary shown in UI.")
            ],
            required: [],
            propertyOrdering: ["tool_title"]
        ))

        // 9. weather (天气)
        tools.append(AgentToolDefinition(
            name: "weather",
            description: "Get current weather conditions and forecast for current or specified location via Apple WeatherKit.",
            parameters: [
                "tool_title": AgentToolParam(type: .string, description: "Optional summary shown in UI."),
                "location": AgentToolParam(type: .string, description: "Optional location name or city (defaults to current location).")
            ],
            required: [],
            propertyOrdering: ["tool_title", "location"]
        ))

        // 10. remindersQuery (查询提醒)
        tools.append(AgentToolDefinition(
            name: "remindersQuery",
            description: "Query reminders on this device.",
            parameters: [
                "tool_title": AgentToolParam(type: .string, description: "Optional summary shown in UI."),
                "list_name": AgentToolParam(type: .string, description: "Optional reminder list name filter."),
                "show_completed": AgentToolParam(type: .boolean, description: "Whether to include completed reminders (default false).")
            ],
            required: [],
            propertyOrdering: ["tool_title", "list_name", "show_completed"]
        ))

        // 11. remindersCreate (创建提醒)
        tools.append(AgentToolDefinition(
            name: "remindersCreate",
            description: "Create a reminder on this device.",
            parameters: [
                "tool_title": AgentToolParam(type: .string, description: "Optional summary shown in UI."),
                "title": AgentToolParam(type: .string, description: "Title of the reminder."),
                "due_date": AgentToolParam(type: .string, description: "Optional due date, ISO 8601 (e.g. '2026-10-12T20:00:00')."),
                "notes": AgentToolParam(type: .string, description: "Optional reminder notes."),
                "list_name": AgentToolParam(type: .string, description: "Optional list name to add to.")
            ],
            required: ["title"],
            propertyOrdering: ["tool_title", "title", "due_date", "notes", "list_name"]
        ))

        // 12. remindersComplete (完成提醒)
        tools.append(AgentToolDefinition(
            name: "remindersComplete",
            description: "Mark a reminder as completed on this device.",
            parameters: [
                "tool_title": AgentToolParam(type: .string, description: "Optional summary shown in UI."),
                "title": AgentToolParam(type: .string, description: "Title of the reminder to mark complete."),
                "reminder_id": AgentToolParam(type: .string, description: "Optional unique ID of the reminder.")
            ],
            required: [],
            propertyOrdering: ["tool_title", "title", "reminder_id"]
        ))

        // 13. healthSummary (健康摘要)
        tools.append(AgentToolDefinition(
            name: "healthSummary",
            description: "Read health and activity summary on this device (step count, active energy burned, walking/running distance, sleep analysis).",
            parameters: [
                "tool_title": AgentToolParam(type: .string, description: "Optional summary shown in UI."),
                "days": AgentToolParam(type: .integer, description: "Number of days of health data to query (default 1).")
            ],
            required: [],
            propertyOrdering: ["tool_title", "days"]
        ))

        // [Kelivo Alignment & BUG-01 / BUG-03] 人设本地工具白名单真实门控
        // ［persona］人设未知时不套任何白名单：不知道是谁就等于没名单，
        // 绝不拿全局当前人设的名单顶替（那会错关/错放工具）。
        if let pid = sessionPersonaId,
           let p = PersonaStore.shared.personas.first(where: { $0.id == pid }),
           let toolWhitelist = p.localToolIds {
            if !toolWhitelist.contains("timeInfo") {
                tools.removeAll { $0.name == "timeInfo" || $0.name == "get_time_info" }
            }
            if !toolWhitelist.contains("clipboard") {
                tools.removeAll { $0.name == "clipboard" || $0.name == "clipboard_tool" }
            }
            if !toolWhitelist.contains("textToSpeech") {
                // [AUD8-02] One whitelist id governs the alias pair — they
                // share one implementation, so they share one gate.
                tools.removeAll { $0.name == "textToSpeech" || $0.name == "text_to_speech" || $0.name == "send_voice" }
            }
            if !toolWhitelist.contains("askUser") {
                tools.removeAll { $0.name == "askUser" || $0.name == "ask_user_input_v0" || $0.name == "user_ask" }
            }
            if !toolWhitelist.contains("calculate") {
                tools.removeAll { $0.name == "calculate" }
            }
            if !toolWhitelist.contains("calendarQuery") {
                tools.removeAll { $0.name == "calendarQuery" }
            }
            if !toolWhitelist.contains("calendarCreate") {
                tools.removeAll { $0.name == "calendarCreate" }
            }
            if !toolWhitelist.contains("currentLocation") {
                tools.removeAll { $0.name == "currentLocation" }
            }
            if !toolWhitelist.contains("weather") {
                tools.removeAll { $0.name == "weather" }
            }
            if !toolWhitelist.contains("remindersQuery") {
                tools.removeAll { $0.name == "remindersQuery" }
            }
            if !toolWhitelist.contains("remindersCreate") {
                tools.removeAll { $0.name == "remindersCreate" }
            }
            if !toolWhitelist.contains("remindersComplete") {
                tools.removeAll { $0.name == "remindersComplete" }
            }
            if !toolWhitelist.contains("healthSummary") {
                tools.removeAll { $0.name == "healthSummary" }
            }
            // [T-manual-phase2-5a/6a] 三个新工具同样受人设白名单管：
            // 人设勾掉就不给它看见，和别的本地工具一个规矩。
            if !toolWhitelist.contains("setEnvVar") {
                tools.removeAll { $0.name == "set_env_var" }
            }
            if !toolWhitelist.contains("switchPersona") {
                tools.removeAll { $0.name == "switch_persona" }
            }
            if !toolWhitelist.contains("setTTSDefaultGroup") {
                tools.removeAll { $0.name == "set_tts_default_group" }
            }
        }

        // 表情包抽屉浏览工具：支持模型翻看特定抽屉的完整表情包目录
        tools.append(AgentToolDefinition(
            name: "browse_stickers",
            description: "Browse the full sticker catalog of a specific drawer/category (e.g. 委屈, 撒娇, 开心, 嘲讽, 难过) to pick a suitable sticker.",
            parameters: [
                "drawer": AgentToolParam(type: .string, description: "The name of the drawer/category to browse (e.g. 委屈, 撒娇, 开心, 嘲讽).")
            ],
            required: ["drawer"],
            propertyOrdering: ["drawer"]
        ))

        // [T-manual-phase2-5a] set_env_var — 把用户在对话里给的密钥存进
        // Keychain。不走 minis-config：EnvVarsCollection.add() 是故意抛
        // permissionDenied 的（值只走 Keychain 和用户界面），所以这里直接
        // 调 EnvVarStore.add()。工具返回里绝不回显值。
        tools.append(AgentToolDefinition(
            name: "set_env_var",
            description: "Store one environment variable the user gave you in this conversation. Only call it when the user told you the value in chat, or explicitly asked you to store one. The value goes straight into the Keychain and is never echoed back in the result, the log, or any file. If the user has not given you a value, do not invent one — send them the deep link instead.",
            parameters: [
                "tool_title": AgentToolParam(type: .string, description: "A concise 5-10 word summary shown to the user (e.g. 'Store API key for service X'). Never include the value itself."),
                "key": AgentToolParam(type: .string, description: "The variable name, e.g. OPENAI_API_KEY. Letters, digits and underscore, must start with a letter."),
                "value": AgentToolParam(type: .string, description: "The value the user gave you in this conversation. If they did not give one, do not call this tool."),
                "note": AgentToolParam(type: .string, description: "Optional one-line note about what this variable is for. Must not contain the value."),
            ],
            required: ["tool_title", "key", "value"],
            propertyOrdering: ["tool_title", "key", "value", "note"]
        ))

        // [T-manual-phase2-6a] switch_persona — 换全局当前人设。只换默认，
        // 当前这轮对话的人设在建会话时定死了，不改（实现在执行函数里核对）。
        tools.append(AgentToolDefinition(
            name: "switch_persona",
            description: "Switch the app's current persona (the default identity for NEW conversations). This does NOT change the persona of the conversation you are in right now — that one was fixed when the session was created. Use it when the user says 'switch to <name>' or '以后都用 <name>'. If the name does not match exactly one persona, the result lists the available ones — ask the user which, do not guess.",
            parameters: [
                "tool_title": AgentToolParam(type: .string, description: "A concise 5-10 word summary shown to the user (e.g. 'Switch persona to <name>')."),
                "persona": AgentToolParam(type: .string, description: "The persona name or id. Must match exactly one entry in the persona list."),
            ],
            required: ["tool_title", "persona"],
            propertyOrdering: ["tool_title", "persona"]
        ))

        // [T-manual-phase2-6a] set_tts_default_group — 换默认 TTS 分组。
        // 单次换声音用 send_voice 的 voice/group 参数，不用这个。
        tools.append(AgentToolDefinition(
            name: "set_tts_default_group",
            description: "Change the DEFAULT TTS group — the voice used from now on when send_voice does not name one. This does not change the voice of any single message: for a one-off voice, pass voice= or group= to send_voice instead. Use this only when the user says something like '以后都用这个声音'. If the name does not match exactly one group, the result lists the groups — ask, do not guess.",
            parameters: [
                "tool_title": AgentToolParam(type: .string, description: "A concise 5-10 word summary shown to the user (e.g. 'Set default TTS group to 温柔')."),
                "group": AgentToolParam(type: .string, description: "The TTS group name or id. Must match exactly one configured group."),
            ],
            required: ["tool_title", "group"],
            propertyOrdering: ["tool_title", "group"]
        ))

        // [T-manual-phase2-3a] 子代理不能问用户：它跑在隐藏子会话里，
        // 没有人能回答，问了就是干等到超时。这和上游 user_ask 的
        // computeUserAskExposure 是同一条规矩（sub agent → 不给）。
        if isSubAgentChild {
            tools.removeAll { $0.name == "ask_user_input_v0" || $0.name == "askUser" || $0.name == "user_ask" }
        }

        // [batch1] Global tool switches (AgentToolSwitch): OFF means removed,
        // not refused — the model never sees a switched-off tool in the schema.
        // Applied last so it covers every append path (incl. persona-whitelist
        // survivors above).
        tools.removeAll { !AgentToolSwitch.isToolEnabled($0.name) }

        // [batch3-voice 11-28] AI 语音开关：关着就让它从 schema 里消失，跟
        // AgentToolSwitch 一个待遇。原来只在派发时拒绝——模型看得见、调不动，
        // 白占定义、还会以为自己能发语音。没配 TTS 时同理（发了也合成不出来）。
        // 三个名字共用一套实现，一起摘。
        let voiceTools: Set<String> = ["send_voice", "textToSpeech", "text_to_speech"]
        // sessionId 为 nil（还没绑定会话）时不摘：这种状态下开关读不出值，
        // 摘掉会把语音功能整个弄没，而派发层此时也不拦。只在拿到明确「关」
        // 的时候才摘。
        let voiceOff = sessionId.map { !AIVoiceMessageComposer.voiceRepliesEnabled(sessionId: $0) } ?? false
        if voiceOff || !TTSPaper.hasConfiguredVoice() {
            tools.removeAll { voiceTools.contains($0.name) }
        }

        return tools
    }

}

// MARK: - Capabilities Catalog & Vector Router Hook (Progressive Disclosure)

/// Categorized capability in the progressive disclosure directory.
public struct CatalogItem: Identifiable, Sendable {
    public let id: String
    public let name: String
    public let category: CatalogCategory
    public let synopsis: String      // Concise trigger condition & purpose
    public let quickSyntax: String    // Fast usage example
    public let docRef: String        // Where to query full documentation

    public init(id: String, name: String, category: CatalogCategory, synopsis: String, quickSyntax: String, docRef: String) {
        self.id = id
        self.name = name
        self.category = category
        self.synopsis = synopsis
        self.quickSyntax = quickSyntax
        self.docRef = docRef
    }
}

public enum CatalogCategory: String, CaseIterable, Sendable {
    case system = "System & Shell"
    case apple = "Apple Native Frameworks"
    case webMedia = "Web & Communication"
    case memoryExtensions = "Memory & Extensions"
    case together = "一起听"
}

/// [T-vector-router-hook] Extension point for dedicated embedding / vector router model.
/// When configured, the router dynamically selects relevant tools based on user prompt.
public protocol VectorCatalogRouterProtocol: AnyObject, Sendable {
    func route(query: String, availableItems: [CatalogItem]) async throws -> [CatalogItem]
}

public final class ToolCatalogRouter: @unchecked Sendable {
    public static let shared = ToolCatalogRouter()

    /// Plug-and-play hook for vector / embedding routing model.
    public var vectorRouter: (any VectorCatalogRouterProtocol)?

    public func defaultCatalogItems() -> [CatalogItem] {
        [
            // System & Shell
            CatalogItem(
                id: "shell_execute",
                name: "shell_execute",
                category: .system,
                synopsis: "Execute commands/scripts in isolated Linux iSH shell (Alpine aarch64).",
                quickSyntax: "tool call: shell_execute(command: \"...\")",
                docRef: "Tool schema (timeout default 900s, delay for polling)"
            ),
            CatalogItem(
                id: "file_ops",
                name: "file_read / file_write / file_edit",
                category: .system,
                synopsis: "Direct Linux filesystem manipulation (faster/atomic).",
                quickSyntax: "tool calls: file_read, file_write (split large content), file_edit",
                docRef: "Tool schemas"
            ),
            CatalogItem(
                id: "minis-config",
                name: "minis-config",
                category: .system,
                synopsis: "Read or change app settings (providers, models, groups, envvars).",
                quickSyntax: "minis-config get <key> | set <key> <val>",
                docRef: "minis-config --help | minis-config topic-help <topic>"
            ),
            CatalogItem(
                id: "minis-scheduled",
                name: "minis-scheduled",
                category: .system,
                synopsis: "Schedule delayed or recurring prompts; prefill shell commands; proactive autonomy pulses.",
                quickSyntax: "minis-scheduled create --prompt \"...\" --after 10m [--command \"<cmd>\" | --pulse]",
                docRef: "minis-scheduled --help (supports --command prefill, --pulse autonomous heartbeat, --target follow-up default in chat)"
            ),
            CatalogItem(
                id: "minis-sessions-cli",
                name: "minis-sessions-cli",
                category: .system,
                synopsis: "Manage and inspect past conversation sessions.",
                quickSyntax: "minis-sessions-cli list | messages --id <sid> [--tools]",
                docRef: "minis-sessions-cli --help"
            ),
            CatalogItem(
                id: "minis-model-use",
                name: "minis-model-use",
                category: .system,
                synopsis: "Single-shot invocation of pre-configured secondary models. For image generation, --model may be omitted: the run uses the configured Image Output model group. If no Image Output group is configured, the run lists image-capable models from your configured APIs instead of running: ask the user which one to use, then re-run with --model. For video generation, pass --slot video with --model omitted: the run uses the configured Video Output model group (same listing + ask flow when unset); the video model generates the video, this command pipes it back. For embeddings, pass --slot embedding with --model omitted: the run uses the configured Embedding group (same listing + ask flow when unset); embedding models are called through passthrough to the provider's embeddings endpoint.",
                quickSyntax: "minis-model-use run --model <id> --input <json>",
                docRef: "minis-model-use --help (list --all widens beyond the Agent Loop)"
            ),
            // [B28 C-2 / F-1] `minis-theme` 一直没进能力目录，而这份目录是
            // 唯一告诉模型"你会什么"的清单 —— 用户说"帮我做套粉色主题"，
            // 模型根本想不到有这个能力。技能正文里提过它，但技能注入要过
            // 人设白名单和条数上限，靠不住。
            CatalogItem(
                id: "minis-theme",
                name: "minis-theme",
                category: .system,
                synopsis: "Read or change the app's look: colors per role/scope, wallpapers, thinking-card font sizes, avatar, theme library (AI use is partial: layout locked, icons list-only).",
                quickSyntax: "minis-theme get | apply --file <json> | color --list --scope chat | list | use --id <id>",
                docRef: "minis-theme --help (get/apply/export/reset/undo/avatar/wallpaper/color/save/list/use/rename/delete; icon --list only)"
            ),
            CatalogItem(
                id: "open_terminal",
                name: "Interactive Terminal",
                category: .system,
                synopsis: "Interactive terminal for stdin tasks (passwords, ssh, htop).",
                quickSyntax: "[Open Terminal](minis-clone://open_terminal?init_command=...)",
                docRef: "Markdown link with percent-encoded init_command"
            ),

            // Together: 一起听播放器控制（原生 together_* 工具，不走 shell）
            CatalogItem(
                id: "together",
                name: "together",
                category: .together,
                synopsis: "一起听播放器（原生工具）：一起听曲库里的本地音乐，放的是 /var/minis/shared/together/music。用 together_lib 查曲库拿 trackId，together_play 放歌，together_pause / together_resume / together_next / together_prev / together_seek / together_mode / together_queue 控制。每个动作一次工具调用，立刻生效。",
                quickSyntax: "together_lib | together_play trackId | together_pause | together_resume | together_next | together_prev | together_seek 秒 | together_mode | together_queue",
                docRef: "together_* native tools (see schema)"
            ),

            // [T-catalog-compact] Apple 原生工具不再走 CatalogItem，见
            // renderCatalogFragment 里 appleCompactSection 的拼接点。
            // 22 条完整条目每轮约 2268 token，而这批工具绝大多数轮次用不到；
            // 压成「名字 — 干什么 | 怎么调」省下约 500 token，名字和语法都还在，
            // 少掉的是 docRef 那一列（都是 `<cmd> --help`，说了等于没说）。
            // 不删条目：名字留着，模型才知道自己有这么些工具。


            // [T-catalog-compact] 这一条是**工具**不是 CLI，保留完整条目——
            // 它不是薄封装，参数形态（calendarCreate / healthSummary 等）
            // 只有这里写得出，压掉就等于让模型猜。
            CatalogItem(
                id: "device_data_tools",
                name: "weather / currentLocation / calendar* / reminders* / healthSummary",
                category: .system,
                synopsis: "Structured wrappers over Apple frameworks: weather (location is geocoded to lat/lng first), location, calendar query+create, reminders query+create+complete, health summary.",
                quickSyntax: "tool calls: weather(location), currentLocation, calendarQuery(range), calendarCreate(title,start_time,end_time), remindersQuery(list_name), remindersCreate(title,due_date), remindersComplete(reminder_id), healthSummary",
                docRef: "Tool schemas (the apple-* CLI entries below are the raw equivalents)"
            ),
            // Memory & Extensions
            CatalogItem(
                id: "memory_tools",
                name: "memory_write / memory_get",
                category: .memoryExtensions,
                synopsis: "Persistent memory logging (YYYY-MM-DD.md) and keyword recall.",
                quickSyntax: "tool calls: memory_write(content: \"...\"), memory_get(keywords: \"...\")",
                docRef: "Tool schema"
            ),
            CatalogItem(
                id: "skills_catalog",
                name: "Skills",
                category: .memoryExtensions,
                synopsis: "Reusable instruction playbooks at /var/minis/skills/<id>/SKILL.md.",
                quickSyntax: "Read /var/minis/skills/<id>/SKILL.md before executing",
                docRef: "List /var/minis/skills/ to discover"
            ),
            CatalogItem(
                id: "subagent_task",
                name: "subagent_task",
                category: .memoryExtensions,
                synopsis: "Delegate a self-contained job to a sub agent with its own tool loop; returns a result message later.",
                quickSyntax: "tool call: subagent_task(task: \"...\", agent: \"...\", wait: true|false)",
                docRef: "Tool schema (status/steer/cancel/resume actions)"
            ),
            CatalogItem(
                id: "ask_user",
                name: "askUser / ask_user_input_v0",
                category: .memoryExtensions,
                synopsis: "Ask the user a question on an in-chat card and wait for the answer (options / confirm / free text).",
                quickSyntax: "tool call: askUser(questions: [{type: \"options\", question: \"...\", options: [...]}])",
                docRef: "Tool schema"
            ),
            CatalogItem(
                id: "device_utility_tools",
                name: "calculate / timeInfo / clipboard / read_image",
                category: .system,
                synopsis: "Built-in device utilities: math evaluation, local date-time, clipboard read/write, image inspection.",
                quickSyntax: "tool calls: calculate(expression), timeInfo, clipboard(action: read|write), read_image(path)",
                docRef: "Tool schemas"
            ),
            CatalogItem(
                id: "browse_stickers",
                name: "browse_stickers",
                category: .webMedia,
                synopsis: "Browse one sticker drawer's full catalog to pick an exact sticker id before sending.",
                quickSyntax: "tool call: browse_stickers(drawer: \"撒娇\")",
                docRef: "Tool schema"
            ),
            CatalogItem(
                id: "mcp_catalog",
                name: "MCP Servers",
                category: .memoryExtensions,
                synopsis: "External MCP server ecosystem for specialized tools.",
                quickSyntax: "minis-mcp-cli tools <server> | call <server> <tool>",
                docRef: "minis-mcp-cli list | minis-mcp-cli --help"
            ),
            CatalogItem(
                id: "mcp_management",
                name: "add_mcp / list_mcp / remove_mcp / toggle_mcp",
                category: .memoryExtensions,
                synopsis: "Add, list, remove or enable/disable an MCP server from chat (two-stage: probe first, then write after the owner confirms).",
                quickSyntax: "tool calls: list_mcp, add_mcp(name, transport, url|command), toggle_mcp(name, enabled), remove_mcp(name)",
                docRef: "Tool schemas"
            )
        ]
    }

    // [F3] Tool names each catalog item advertises, keyed by item id.
    // The catalog is static text, but the schema is not: tools disappear
    // behind the memory toggle, the persona whitelist, the tool switches,
    // Vision Group availability and the web-search config. Filtering the
    // fragment against this turn's schema keeps the model from being told
    // it has a tool it cannot call. Items that describe shell-run CLIs
    // list "shell_execute": the CLI is only callable while the shell
    // tool is in the schema.
    static let catalogItemToolNames: [String: [String]] = [
        "shell_execute": ["shell_execute"],
        "file_ops": ["file_read", "file_write", "file_edit"],
        "minis-config": ["shell_execute"],
        "minis-scheduled": ["shell_execute"],
        "minis-sessions-cli": ["shell_execute"],
        "minis-model-use": ["shell_execute"],
        "minis-theme": ["shell_execute"],
        "open_terminal": ["shell_execute"],
        "together": ["together_play", "together_pause", "together_resume", "together_next", "together_prev", "together_seek", "together_mode", "together_queue", "together_lib", "together_delete", "together_note", "together_mood", "together_resonance", "together_claim"],
        "device_data_tools": ["weather", "currentLocation", "calendarQuery", "calendarCreate", "remindersQuery", "remindersCreate", "remindersComplete", "healthSummary"],
        "memory_tools": ["memory_write", "memory_get"],
        "skills_catalog": ["file_read", "shell_execute"],
        "subagent_task": ["subagent_task"],
        "ask_user": ["askUser", "ask_user_input_v0", "user_ask"],
        "device_utility_tools": ["calculate", "timeInfo", "clipboard", "read_image"],
        "browse_stickers": ["browse_stickers"],
        "mcp_catalog": ["shell_execute"],
        "mcp_management": ["add_mcp", "list_mcp", "remove_mcp", "toggle_mcp"],
    ]

    /// Wildcard name segments in the catalog (e.g. "calendar*" covers both
    /// calendar tools) and the tool names each one stands for.
    static let catalogWildcardGroups: [String: [String]] = [
        "calendar*": ["calendarQuery", "calendarCreate"],
        "reminders*": ["remindersQuery", "remindersCreate", "remindersComplete"],
    ]

    /// Filter catalog items to the tools actually available in this turn.
    /// `availableToolNames` is the set of tool names in the schema
    /// (`makeAgentTools()`). An item is dropped when none of its tools
    /// is available; when only some are, the unavailable names are
    /// removed from its rendered name and quick syntax. Items with no
    /// entry in `catalogItemToolNames` are kept as-is.
    func filteredCatalogItems(_ items: [CatalogItem], availableToolNames: Set<String>) -> [CatalogItem] {
        items.compactMap { item in
            guard let advertised = Self.catalogItemToolNames[item.id] else { return item }
            let kept = advertised.filter { availableToolNames.contains($0) }
            guard !kept.isEmpty else { return nil }
            guard kept.count != advertised.count else { return item }
            return CatalogItem(
                id: item.id,
                name: Self.filteredCatalogName(item.name, keptToolNames: kept),
                category: item.category,
                synopsis: item.synopsis,
                quickSyntax: Self.filteredQuickSyntax(item.quickSyntax, keptToolNames: kept),
                docRef: item.docRef
            )
        }
    }

    /// Drop unavailable tool names from a slash-separated catalog name
    /// ("calculate / timeInfo / clipboard / read_image"). A segment is
    /// kept when it is an available tool name, a wildcard whose group
    /// still has an available tool, or not a tool name at all.
    static func filteredCatalogName(_ name: String, keptToolNames: [String]) -> String {
        let kept = Set(keptToolNames)
        let allTools = Set(Self.catalogItemToolNames.values.flatMap { $0 })
        let segments = name.components(separatedBy: " / ")
        guard segments.count > 1 else { return name }
        let keptSegments = segments.filter { segment in
            if let group = catalogWildcardGroups[segment] {
                return group.contains { kept.contains($0) }
            }
            return kept.contains(segment) || !allTools.contains(segment)
        }
        return keptSegments.isEmpty ? name : keptSegments.joined(separator: " / ")
    }

    /// Drop unavailable tool calls from a "tool call(s): ..." quick
    /// syntax. Fragments are split on top-level commas (commas inside
    /// parentheses/brackets/braces/quotes do not split); a fragment is
    /// kept when the tool name it starts with is available, or when it
    /// does not name a tool at all. Non-call-list syntaxes are returned
    /// unchanged.
    static func filteredQuickSyntax(_ syntax: String, keptToolNames: [String]) -> String {
        let kept = Set(keptToolNames)
        let prefix: String
        let rest: String
        if syntax.hasPrefix("tool calls: ") {
            prefix = "tool calls: "
            rest = String(syntax.dropFirst(prefix.count))
        } else if syntax.hasPrefix("tool call: ") {
            prefix = "tool call: "
            rest = String(syntax.dropFirst(prefix.count))
        } else {
            return syntax
        }
        let fragments = splitTopLevelCommas(rest)
        let keptFragments = fragments.filter { fragment in
            let head = fragment.trimmingCharacters(in: .whitespaces)
            let name = head.prefix(while: { $0.isLetter || $0.isNumber || $0 == "_" })
            return name.isEmpty || kept.contains(String(name))
        }
        guard !keptFragments.isEmpty else {
            return prefix + keptToolNames.joined(separator: ", ")
        }
        return prefix + keptFragments.joined(separator: ", ")
    }

    /// Split on commas that are not nested inside (), [], {} or quotes.
    static func splitTopLevelCommas(_ text: String) -> [String] {
        var out: [String] = []
        var depth = 0
        var inSingle = false
        var inDouble = false
        var current = ""
        for ch in text {
            switch ch {
            case "'" where !inDouble:
                inSingle.toggle()
                current.append(ch)
            case "\"" where !inSingle:
                inDouble.toggle()
                current.append(ch)
            case "(", "[", "{" where !inSingle && !inDouble:
                depth += 1
                current.append(ch)
            case ")", "]", "}" where !inSingle && !inDouble:
                depth = max(0, depth - 1)
                current.append(ch)
            case "," where depth == 0 && !inSingle && !inDouble:
                out.append(current)
                current = ""
            default:
                current.append(ch)
            }
        }
        out.append(current)
        return out.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    /// Renders the catalog as a compact, structured Markdown index.
    /// When `availableToolNames` is given (the tool names in this turn's
    /// schema), items advertising no available tool are dropped, and
    /// partially available items list only their available tools; the
    /// Apple CLI section is dropped when `shell_execute` is unavailable.
    /// When it is nil, the full static catalog renders as before.
    public func renderCatalogFragment(items: [CatalogItem]? = nil, availableToolNames: Set<String>? = nil) -> String {
        var activeItems = items ?? defaultCatalogItems()
        if let availableToolNames {
            activeItems = filteredCatalogItems(activeItems, availableToolNames: availableToolNames)
        }
        var out = "## Capabilities & Tools Catalog (Progressive Disclosure Index)\n"
        out += "All tools and CLIs support `--help` for full flags and syntax. Query details only when needed.\n\n"

        for cat in CatalogCategory.allCases {
            let catItems = activeItems.filter { $0.category == cat }
            guard !catItems.isEmpty else { continue }
            out += "### \(cat.rawValue)\n"
            for item in catItems {
                out += "- `\(item.name)`: \(item.synopsis) [Usage: `\(item.quickSyntax)`] (Spec: \(item.docRef))\n"
            }
            out += "\n"
        }
        // [T-catalog-compact] Apple 原生 CLI 单独一段，一行一条。这 22 个是
        // 系统框架的薄封装，绝大多数轮次用不到，但名字必须留着——模型不知道
        // 有 apple-alarm 就会编个 crontab 出来。语法留、docRef 去掉（都是
        // `<cmd> --help`）。见 renderAppleCompactSection。
        if let compact = ToolCatalogRouter.appleCompactSection(availableToolNames: availableToolNames), !compact.isEmpty {
            out += "### Apple Native Frameworks\n" + compact + "\n\n"
        }
        return out.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Apple 原生 CLI 的压缩目录。名字 + 一句话 + 语法，一行一条。
    /// When `availableToolNames` is given, the whole section is omitted
    /// unless `shell_execute` is available (every row is a shell-run CLI),
    /// and the structured-wrapper row is omitted unless at least one of
    /// the device tools it names is available.
    static func appleCompactSection(availableToolNames: Set<String>? = nil) -> String? {
        if let availableToolNames, !availableToolNames.contains("shell_execute") {
            return nil
        }
        let rows: [(String, String, String)] = [
            ("apple-vision", "Image analysis (OCR, barcodes, faces, similarity, overlap)", "apple-vision ocr|classify|similarity|overlap <img...>"),
            ("apple-healthkit", "Query or record Apple Health data (vitals, sleep, workouts)", "apple-healthkit batch --types <t1,t2> --days N"),
            ("apple-homekit", "Control HomeKit accessories and scenes", "apple-homekit list | search | set --name ... --characteristic ... --value ..."),
            ("apple-maps", "POI search, route navigation, travel ETA", "apple-maps search|route|eta ..."),
            ("apple-player", "Media playback control (play returns a session_id)", "apple-player play|pause|resume|seek|status|stop"),
            ("apple-alarm", "iOS system alarms and countdown timers", "apple-alarm ... (view at minis-clone://views/alarm)"),
            ("apple-open", "Open system URI schemes via the iOS handler", "apple-open <url>"),
            ("apple-device", "Device facts and battery state", "apple-device ..."),
            ("apple-clipboard", "Read, write, or clear the clipboard (needs permission)", "apple-clipboard get|set|clear"),
            ("apple-location", "GPS position, reverse/forward geocode", "apple-location ..."),
            ("apple-photos", "Photo library: list, albums, stats, export to /var/minis/", "apple-photos ..."),
            ("apple-calendar", "Calendar events: list, create, update, delete", "apple-calendar ..."),
            ("apple-reminders", "Reminders: list, lists, create, update, complete, delete", "apple-reminders ..."),
            ("apple-weather", "WeatherKit forecasts: current, hourly, daily, alerts", "apple-weather ..."),
            ("apple-media", "Now-playing info and Music transport control", "apple-media ..."),
            ("apple-notification", "Local notifications: pending, delivered, auth status", "apple-notification ..."),
            ("apple-bluetooth", "BLE scan, connect, read/write characteristics", "apple-bluetooth ..."),
            ("apple-nfc", "NFC tag reading and NDEF writing (iOS 26+, device dependent)", "apple-nfc ..."),
            ("apple-nlp", "On-device NLP: language detect, tokenize, POS, NER, sentiment", "apple-nlp ..."),
            ("apple-speech", "Speech-to-text on an audio file", "apple-speech <file>"),
            ("apple-speak", "One-off spoken announcement (not recorded in chat)", "apple-speak <text>"),
            ("weather/currentLocation/calendar*/reminders*/healthSummary", "Structured wrappers over the same frameworks", "tool call: weather(...) | calendarEvents(...)"),
        ]
        // [F3] The last row names the structured device tools, not a CLI:
        // drop it when none of those tools is in this turn's schema.
        var keptRows = rows
        if let availableToolNames {
            let deviceTools = ["weather", "currentLocation", "calendarQuery", "calendarCreate", "remindersQuery", "remindersCreate", "remindersComplete", "healthSummary"]
            keptRows = rows.filter { row in
                guard row.0 == "weather/currentLocation/calendar*/reminders*/healthSummary" else { return true }
                return deviceTools.contains { availableToolNames.contains($0) }
            }
        }
        guard !keptRows.isEmpty else { return nil }
        return keptRows.map { "- `\($0.0)` — \($0.1) | `\($0.2)`" }.joined(separator: "\n")
    }
}


// MARK: - Sub agent roster  [batch7][G5]

extension AIChatViewModel {
    /// The "which sub agent for which job" section of the system prompt.
    ///
    /// [batch7][G5] Built from the same roster the `agent` parameter's
    /// enumValues come from, so a name can never be advertised in one and
    /// rejected by the other. The per-line Model note tells the model where
    /// each agent runs (a pinned group vs Auto), which is information only —
    /// the model does not choose it — but explains why two agents can behave
    /// differently on the same task.
    ///
    /// Cost is bounded by SubAgentLimits (10 × (40 + 200) chars), with a
    /// defensive prefix(200) here in case a definition reached storage through
    /// some path that skipped the clamp.
    @MainActor
    static func subAgentRosterSection() -> String {
        let roster = SubAgentStore.shared.subAgents
        guard !roster.isEmpty else { return "" }
        let store = ProviderConfigStore.shared
        var lines = ["Available sub agents (pass the name as \(SubAgentDefinition.toolName).agent):"]
        for def in roster {
            let desc = String(def.description.prefix(SubAgentLimits.descriptionMaxLength))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let model: String
            if let gid = def.modelGroupId, let group = store.group(for: gid) {
                // Pinned by the user: every run of this agent uses the group.
                model = "fixed — \(group.name)"
            } else {
                // Auto: the resolver follows this conversation's model.
                model = "Auto — follows this conversation's model"
            }
            lines.append("- \(def.name) — \(desc) Model: \(model).")
        }
        lines.append("Prefer a specific sub agent when its description matches; otherwise use the general one.")
        return lines.joined(separator: "\n") + "\n"
    }
}
