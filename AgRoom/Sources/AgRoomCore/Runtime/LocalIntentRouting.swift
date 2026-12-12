import Foundation

/// Advisory classification only. Unknown or malformed domains fall back to ordinary discovery.
public protocol IntentClassifying: Sendable {
    func classifyIntent(_ query: String, timeout: TimeInterval) async throws -> String?
}

enum AutomaticWorkflowDecision {
    static func resolve(route: LocalIntentRoute?, query: String, previous: ChatMode) -> ChatMode {
        let text = String(query.prefix(4_000)).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if ToolRoutingHints.browserInteraction(text), !isEngineeringRequest(text), !ToolRoutingHints.explicitExecution(text) {
            return .chat
        }
        if route?.domains.contains(.coding) == true { return .coding }
        // The small model sometimes labels software repair as execution. Keep a conservative
        // engineering fallback, without expanding tools, permissions or execution authority.
        let uncertain = route == nil || route?.domains == [.execution] || route?.domains == [.unknown]
        if uncertain, isEngineeringRequest(text) { return .coding }
        if previous == .coding, route == nil || route?.domains == [.conversation] || route?.domains == [.unknown],
           ["继续", "继续。", "继续吧", "接着做", "再试一次", "修好它", "continue", "continue.", "go on", "try again", "fix it"].contains(text) {
            return .coding
        }
        return .chat
    }

    private static func isEngineeringRequest(_ text: String) -> Bool {
        let chineseAction = ["修复", "修正", "编译", "构建", "单元测试", "重构", "实现", "改代码", "写代码", "编程"].contains { text.contains($0) }
        let chineseTarget = ["代码", "函数", "程序", "项目", "仓库", "组件", "编译", "构建"].contains { text.contains($0) }
        let englishAction = text.range(of: #"\b(fix|debug|refactor|implement|compile|build|test|patch)\b"#, options: .regularExpression) != nil
        let englishTarget = text.range(of: #"\b(code|function|software|app|project|repository|repo|compiler|crash|bug|tests?)\b|\.(swift|py|tsx?|jsx?|rs|go|cpp)\b"#, options: .regularExpression) != nil
        return (chineseAction || englishAction) && (chineseTarget || englishTarget)
    }
}

/// Public weights and non-private preferences only. Routing inputs/results have no global cache.
public struct LocalIntentRoutingSettings: Sendable, Equatable {
    public static let enabledKey = "agroom.intentRouting.enabled"
    public static let modelPathKey = "agroom.intentRouting.modelPath"
    public static let modelFileName = "LFM2.5-350M-Q8_0.gguf"
    public static var defaultModelURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Documents/AgRoom/models/LFM2.5-350M")
            .appendingPathComponent(modelFileName)
    }
    public var isEnabled: Bool
    public var modelPath: String

    public init(isEnabled: Bool = true, modelPath: String = Self.defaultModelURL.path) {
        self.isEnabled = isEnabled
        self.modelPath = modelPath
    }

    public static func load() -> Self {
        let defaults = UserDefaults.standard
        return Self(isEnabled: defaults.object(forKey: enabledKey) == nil || defaults.bool(forKey: enabledKey),
                    modelPath: defaults.string(forKey: modelPathKey) ?? defaultModelURL.path)
    }
}

enum LocalIntentDomain: String, CaseIterable, Decodable, Hashable, Sendable {
    case conversation, files, coding, execution, knowledge, memory, mail, web, browser
    case reminders, notes, apps, scheduling, agents, database, skills, management, unknown

    var description: String {
        switch self {
        case .conversation: "chat greetings concepts inline translation word meanings grammar 闲聊 问候 概念解释 纯文本翻译 词义 语法"
        case .files: "file folder document OCR 文件 文件夹 文档"
        case .coding: "programming source code repository build compile fix test 编程 代码 构建 编译 修复"
        case .execution: "execute shell command Python script 执行 命令 脚本"
        case .knowledge: "saved knowledge retrieval RAG 知识库 检索 已保存资料"
        case .memory: "persistent memory user preference 记忆 偏好"
        case .mail: "mail email inbox attachment 邮件 邮箱 收件箱"
        case .web: "internet search news website 互联网 搜索 新闻"
        case .browser: "browser webpage click form 浏览器 网页操作 点击 表单"
        case .reminders: "reminder todo notification 提醒 待办 通知"
        case .notes: "note recording transcription 笔记 录音 转写"
        case .apps: "native mini app 原生 小应用"
        case .scheduling: "recurring scheduled task report 定时任务 定期报告"
        case .agents: "delegate assistant agent team 智体 委派 团队"
        case .database: "database SQL MySQL 数据库"
        case .skills: "skill reusable workflow 技能 工作流"
        case .management: "backup restore content management 备份 恢复 内容管理"
        case .unknown: "unclear unsupported missing reference 无法确定 缺少指代上下文"
        }
    }

    func matches(tool name: String) -> Bool {
        switch self {
        case .conversation, .unknown: false
        case .files: name.hasPrefix("files_") || ["ocr_recognize", "video_frames", "transcribe_audio", "workspace_folder_draft"].contains(name)
        case .coding: name.hasPrefix("repo_") || name.hasPrefix("project_") || name.hasPrefix("coding_") || name.hasPrefix("files_")
        case .execution: ["shell_run", "python_execute", "skill_run_script"].contains(name)
        case .knowledge: name.hasPrefix("knowledge_")
        case .memory: name.hasPrefix("memory_")
        case .mail: name.hasPrefix("mail_")
        case .web: name.hasPrefix("web_") || name.hasPrefix("docs_")
        case .browser: name.hasPrefix("browser_")
        case .reminders: name.hasPrefix("reminders_") || name == "notify_user"
        case .notes: name.hasPrefix("notes_") || name.hasPrefix("note_") || name == "transcribe_audio"
        case .apps: name.hasPrefix("apps_")
        case .scheduling: name.hasPrefix("schedule_")
        case .agents: name.hasPrefix("agent_") || name == "team_run"
        case .database: name.hasPrefix("sql_") || name.hasPrefix("mysql_")
        case .skills: name.hasPrefix("skill_")
        case .management: ["backup_", "agents_", "sessions_", "knowledge_", "memory_", "skill_"].contains { name.hasPrefix($0) }
        }
    }
}

/// Advisory schema hints from the current request. These never register tools or grant execution.
enum ToolRoutingHints {
    static let browserEntries: Set<String> = ["browser_list", "browser_open", "browser_read"]
    static func desktopInteraction(_ request: String) -> Bool {
        let text = String(routingDirective(request).prefix(4_000)).lowercased()
        return text.range(of: #"(?:打开|打開|启动|啟動|操作|点击|點擊|连接|連接).{0,48}(?:应用|應用|软件|軟體|客户端|客戶端|桌面|windows app)|\b(?:open|launch|start|operate|click|connect)\b.{0,48}\b(?:app|application|client|desktop)\b|(?:桌面|desktop|computer use|computeruse).{0,24}(?:操控|控制|操作|点击|點擊|control|click)"#, options: .regularExpression) != nil
    }
    static let executionTools: Set<String> = ["shell_run", "python_execute", "skill_run_script"]

    enum AttachmentReference { case image, file, previousResult }
    static let fileLocation = #"(?i)(?:^|\s|[\x60"“「：:])~?/(?!/)\S+|\.(?:txt|md|docx?|xlsx?|pptx?|pdf|png|jpe?g|heic|csv)(?![a-z0-9])"#

    /// Text supplied after an inline translation prompt is material, even when it
    /// mentions an old screenshot or contains a verb that is also a tool alias.
    static func routingDirective(_ request: String) -> String {
        let query = TaskInstructions.text(in: request)
        guard let separator = query.prefix(120).firstIndex(where: { $0 == ":" || $0 == "：" }),
              !query.contains("://"),
              query.range(of: fileLocation, options: .regularExpression) == nil else { return query }
        let lead = String(query[..<separator])
        guard lead.range(of: #"(?i)翻[译譯]|[翻译譯][成为為]|\btranslate\b"#, options: .regularExpression) != nil else { return query }
        return lead + ":"
    }

    /// Only the current instruction can select an earlier attachment. A short continuation
    /// binds to the immediately preceding turn, never to a search through older uploads.
    static func attachmentReference(_ query: String, hasNewFiles: Bool = false) -> AttachmentReference? {
        let text = String(query.prefix(4_000)).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let earlier = #"上[一张張个個份回轮輪]|刚才|剛才|前面|之前|上面|前一|先前|\b(?:earlier|previous|last|above|before)\b"#
        let refersBack = text.range(of: earlier, options: .regularExpression) != nil
        guard !hasNewFiles || refersBack else { return nil }
        let image = #"[这這那上前][一二三两兩]?[张張](?:截?[图圖]|照片)|[图圖](?:中|里|裡|上的)|(?:截图|截圖|图片|圖片|照片)(?:中|里|裡|上)|再(?:次)?(?:识别|識別|辨識)"#
        let englishImage = #"\b(?:this|that|attached|previous|earlier|last|read the|translate the|from the|in the)\s+(?:screenshot|image|photo|picture)s?\b"#
        if text.range(of: image, options: .regularExpression) != nil ||
            text.range(of: englishImage, options: .regularExpression) != nil ||
            (refersBack && text.range(of: #"截图|截圖|图[片像]|圖[片像]|照片|的[图圖]|\b(?:screenshot|image|picture|photo)s?\b"#, options: .regularExpression) != nil) ||
            readSource(text) == .image {
            return .image
        }
        if (refersBack || text.range(of: #"[这這那](?:个|個|份|些)?(?:文件|附件|文档|文檔|檔案)|\b(?:this|that|attached|translate the|read the)\b"#, options: .regularExpression) != nil),
           text.range(of: #"文件|附件|文档|文檔|檔案|\b(?:files?|attachments?|documents?)\b"#, options: .regularExpression) != nil {
            return .file
        }
        guard !hasNewFiles, text.count <= 80 else { return nil }
        let continuation = #"^(?:请|請|帮我|幫我|please\s+)?(?:继续|繼續|接着做|接著做|再试一次|再試一次|continue|go on|try again|do it again)(?:吧|一下)?[。.!！]?$"#
        let selection = #"(?:刚才|剛才|上面|之前)的?那[个個]|第\s*[一二三四五六七八九十两兩0-9]+\s*(?:[个個]?(?:选项|選項)|[个個项項](?=是什么|是什麼|呢|[?？。！!]|$))|\b(?:first|second|third|fourth|fifth|\d+(?:st|nd|rd|th)) (?:one|option)\b|\b(?:that one|the previous one)\b"#
        if text.range(of: continuation, options: .regularExpression) != nil ||
            text.range(of: selection, options: .regularExpression) != nil { return .previousResult }
        return nil
    }

    static func vagueReference(_ query: String) -> Bool {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard text.count <= 80 else { return false }
        return text.range(of: #"^(?:请|請|帮我|幫我)?(?:把)?(?:刚才|剛才|上面|前面)?(?:那个|那個|这个|這個)(?:处理|處理)(?:一下)?[。.!！]?$|^(?:please )?(?:handle|process|do) (?:that|this)(?: one)?[.!]?$"#, options: .regularExpression) != nil
    }

    static func dependsOnHistory(_ query: String) -> Bool {
        let text = String(query.prefix(4_000)).lowercased()
        return vagueReference(text) || attachmentReference(text) != nil ||
            text.range(of: #"刚才|剛才|之前|上面|上一[轮輪句段次]|前面|[这這那][个個些]|继续|繼續|接着|接著|\b(?:previous|earlier|above|continue|that one|the last one|translate (?:it|this|that)$)\b"#, options: .regularExpression) != nil
    }

    static func requestsSavedMailDraft(_ query: String, mailContext: Bool) -> Bool {
        let text = String((query.lowercased().components(separatedBy: "\n\n[attached files]").first ?? "").prefix(4_000))
        guard mailContext || ["邮件", "郵件", "邮箱", "信箱", "封", "email", "reply"].contains(where: text.contains) else { return false }
        return text.components(separatedBy: CharacterSet(charactersIn: "，,。.!！;；\n")).contains { clause in
            guard clause.range(of: #"(?:不要|不必|不需要|不用|别|別).{0,10}(?:存|保存)|\b(?:don['’]t|do not|never) save\b"#, options: .regularExpression) == nil else { return false }
            return clause.range(of: #"(?:存成|存为|存為|存入|存到|只存|保存)\s*(?:为|為|一份)?\s*(?:邮件|郵件)?草稿|\bsave (?:it |this |the reply )?(?:as )?(?:a )?draft\b"#, options: .regularExpression) != nil
        }
    }

    static func prohibitsMailDelivery(_ query: String) -> Bool {
        let text = String((query.lowercased().components(separatedBy: "\n\n[attached files]").first ?? "").prefix(4_000))
        let clauses = text.components(separatedBy: CharacterSet(charactersIn: "，,。.!！;；\n"))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        let prohibitions = ["先别发", "先別發", "先不发", "先不發", "先不用发", "先不用發", "先不要发", "先不要發", "先别寄", "先別寄", "别发邮件", "別發郵件",
                            "不要发送", "不要發送", "不要寄出", "不要发邮件", "不要寄信", "do not send", "don't send", "don’t send", "do not email", "never send"]
        let draftOnly = ["只存草稿", "只保存草稿", "只写草稿", "只寫草稿", "僅存草稿", "只擬草稿", "draft only", "only save a draft"]
        if clauses.contains(where: { clause in
            let directive = clause.replacingOccurrences(of: #"^(?:请|請|麻烦|麻煩|please\s+)"#, with: "", options: .regularExpression)
            return prohibitions.contains(where: directive.hasPrefix) || draftOnly.contains(where: directive.hasPrefix)
                || directive.range(of: #"\b(?:but |and )(?:do not|don['’]t) send\b"#, options: .regularExpression) != nil
        }) { return true }
        let wantsDraft = text.range(of: #"(?:存成|存为|存為|保存为|保存為|保存|写一份|寫一份|擬個|拟个)\s*(?:邮件|郵件)?草稿|\b(?:draft (?:me )?(?:an? |the )?(?:reply|email)|save (?:it |this |the reply )?(?:as )?(?:a )?draft)\b"#, options: .regularExpression) != nil
        let wantsSend = text.range(of: #"发送|發送|寄出|发出|發出|发给|發給|再发|再發|\b(?:send|deliver)\b"#, options: .regularExpression) != nil
        return wantsDraft && !wantsSend
    }

    /// Explicit retrieval language. A bare domain word (e.g. a question about what email is)
    /// can rank a schema but is not a requirement to access private data.
    static func readSource(_ query: String) -> ToolSourceReceipt.Source? {
        let text = String(query.components(separatedBy: "\n\n[Attached files]").first?.prefix(4_000) ?? "").lowercased()
        let mail = text.range(of: #"(?:(?:查|搜|找|读取|讀取|查看).{0,14}(?:收件箱|收件匣|邮箱|信箱|邮件|郵件)|(?:邮箱里|信箱裡|邮件里|郵件裡|邮件中|郵件中|收件箱里|收件匣裡)|\b(?:in|from|search|check|find|read) (?:my |the |last |latest )*(?:inbox|emails?|mailbox)\b)"#, options: .regularExpression) != nil
        let knowledge = text.range(of: #"(?:(?:查|搜|找|检索|檢索).{0,12}(?:知识库|知識庫)|知识库里|知識庫裡|知识库中|知識庫中|\b(?:in|from|search|check) (?:my |the )?knowledge base\b)"#, options: .regularExpression) != nil
        // A report can discuss implementing "use OCR to read images" without asking to
        // inspect an image. Match the requested operation at the start of an action clause.
        let polite = #"^(?:(?:请|請|帮我|幫我|麻烦|麻煩|能否|先|然后|然後|再|并|並)\s*|(?:please|first|then|and|also|can you|could you)\s+)*"#
        let visual = #"(?:(?:this|these|the|that|my|an?|attached|provided|following)\s+)*(?:images?|screenshots?|pictures?|photos?|scans?)\b"#
        let chineseImage = #"(?:这张|這張|该|該|所附|附件中|附件里|下面的|以下的|的)?(?:截图|截圖|图片|圖片|图像|圖像|图中|圖中|图里|圖裡)"#
        let imageAction = "(?:" + [
            "(?:提取|识别|識別|辨识|辨識|读取|讀取)" + chineseImage,
            #"(?:把|将|將|对|對).{0,24}(?:图|圖).{0,15}(?:转成文字|轉成文字|提取文字|识别|辨識|ocr)"#,
            #"(?:使用|用|运行|運行|执行|執行|做)\s*ocr(?=\s*(?:$|识别|識別|辨識|提取|读取|讀取|处理|處理|这张|這張))"#,
            #"ocr\s*"# + chineseImage,
            #"(?:(?:run|use|perform)\s+ocr(?:\s+(?:on|to (?:read|transcribe|scan)))?|ocr)\s+"# + visual,
            #"(?:run|perform)\s+ocr$|\bextract (?:the )?image text\b"#,
            #"(?:use|run) ocr to extract (?:the )?text (?:from|in)\s+"# + visual,
            #"(?:extract (?:the )?text (?:from|in)|read)\s+"# + visual
        ].joined(separator: "|") + ")"
        let image = text.components(separatedBy: CharacterSet(charactersIn: "，,。.!！?？;；：:\n")).contains { clause in
            clause.trimmingCharacters(in: .whitespaces).range(of: polite + imageAction, options: .regularExpression) != nil
        }
        let sources: [ToolSourceReceipt.Source] = (mail ? [.mail] : []) + (knowledge ? [.knowledge] : []) + (image ? [.image] : [])
        return sources.count == 1 ? sources.first : nil
    }

    static func browserInteraction(_ query: String) -> Bool {
        let text = String(query.prefix(4_000)).lowercased()
        let context = text.range(of: #"https?://|\b(browser|website|webpage|portal|oa)\b"#, options: .regularExpression) != nil
            || ["浏览器", "瀏覽器", "网页", "網頁", "网站", "網站"].contains { text.contains($0) }
        let action = ["打开", "打開", "点击", "點擊", "填写", "填寫", "填表", "登录", "登陆", "登入", "提交", "预订", "預訂", "预约", "預約", "订一个", "訂一個", "下单", "下單", "操作", "选择", "選擇"].contains { text.contains($0) }
            || text.range(of: #"\b(open|visit|navigate|click|fill|login|log in|sign in|book|reserve|submit|select|interact)\b"#, options: .regularExpression) != nil
        return context && action
    }

    /// Only a disclosure hint for the current directive, not a parser or an execution grant.
    /// Ambiguous phrasing (including a mere mention of a command) falls back to discovery.
    static func requestsShellExecution(_ query: String) -> Bool {
        let text = String(query.prefix(4_000)).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let english = #"^(?:(?:can|could|would) you\s+)?(?:please\s+)?(?:run|execute|invoke)\s+(?:(?:the following|this|that|the)\s+)?"#
        let chinese = #"^(?:请|請|麻烦|麻煩)?(?:帮我|幫我)?\s*(?:运行|運行|执行|執行|调用|調用)\s*(?:一下\s*)?(?:这条|這條|这个|這個|这段|這段|以下|下面的?)?\s*"#
        let target = #"(?:`|[^\s`]+\.(?:sh|bash|zsh)\b|(?:shell_run|(?:shell\s*)?(?:command|script|命令|指令|脚本|腳本))(?=\s*(?:$|[:：.!！。`]|\n)))"#
        return [english, chinese].contains { text.range(of: $0 + target, options: .regularExpression) != nil }
    }

    static func explicitExecution(_ query: String) -> Bool {
        let text = String(query.prefix(4_000)).lowercased()
        return ["脚本", "腳本", "命令行", "执行代码", "執行程式"].contains { text.contains($0) }
            || text.range(of: #"\b(shell|python|bash|zsh|powershell|script|command)\b"#, options: .regularExpression) != nil
    }

    static func relativeDate(_ query: String) -> Bool {
        let text = String(query.prefix(4_000)).lowercased()
        return ["今天", "今日", "明天", "后天", "後天", "昨天", "前天", "今晚", "明晚", "本周", "这周", "這週", "下周", "下週", "上周", "上週", "本月", "下月", "上月", "今年", "明年", "去年"].contains { text.contains($0) }
            || text.range(of: #"\b(today|tomorrow|yesterday|tonight|now|(?:next|last|this) (?:week|month|year|monday|tuesday|wednesday|thursday|friday|saturday|sunday))\b"#, options: .regularExpression) != nil
    }

    static func currentDateQuestion(_ query: String) -> Bool {
        let text = String(query.prefix(4_000)).lowercased()
        return ["几号", "幾號", "几月", "幾月", "星期几", "星期幾", "几点", "幾點", "当前日期", "目前日期", "现在时间", "現在時間"].contains { text.contains($0) }
            || text.range(of: #"\b(current (?:date|time)|what (?:date|day|time))\b"#, options: .regularExpression) != nil
    }
}

struct LocalIntentRoute: Sendable, Equatable {
    let domains: Set<LocalIntentDomain>

    /// Classify the directive, not the text being translated. A source operation still
    /// needs its normal discovery path even if the final output is a translation.
    static func textQuestion(_ request: String) -> Self? {
        guard request.utf8.count <= 16_000 else { return nil }
        let text = ToolRoutingHints.routingDirective(request).lowercased()
        func matches(_ pattern: String) -> Bool { text.range(of: pattern, options: .regularExpression) != nil }
        if matches(#"^(?:你好|您好|嗨|谢谢|謝謝|hi|hello|thanks|thank you)[!！。.]?$"#) { return Self(domains: [.conversation]) }
        let translation = matches(#"翻[译譯]|[翻译譯][成为為]|[中英日法德][译譯][中英日法德]|[英中日法德][语語文](?:怎[么麼]|如何)(?:[说說]|表[达達])|\b(?:translate|translation|how (?:do (?:i|you)|would you|to) say)\b"#)
        let explanation = matches(#"什么是|什麼是|是什么意思|是什麼意思|什么意思|什麼意思|含义|含義|词义|詞義|语法|語法|解释一下|解釋一下|^(?:请|請)?(?:解释|解釋|介绍一下|介紹一下)|\b(?:what (?:is|are)|what does .{0,120}mean|meaning of|explain|define|grammar)\b"#)
        guard translation || explanation else { return nil }
        if translation {
            var sources = Set<LocalIntentDomain>()
            if matches(#"邮件|郵件|邮箱|信箱|收件|这封|這封|\b(?:e-?mails?|mail|inbox)\b"#) { sources.insert(.mail) }
            if matches(#"网页|網頁|网站|網站|链接|連結|https?://|\b(?:web ?pages?|websites?|urls?|links?)\b"#) { sources.insert(.web) }
            if matches(#"文件|档案|檔案|文档|文檔|附件|[图圖][片像中里裡]|[张張截][图圖]|照片|\b(?:files?|documents?|attachments?|images?|screenshots?|pictures?|photos?|pdf|ocr)\b"#)
                || request.range(of: ToolRoutingHints.fileLocation, options: .regularExpression) != nil {
                sources.insert(.files)
            }
            if !sources.isEmpty { return Self(domains: sources) }
        }
        guard !ToolRoutingHints.dependsOnHistory(text), !ToolRoutingHints.currentDateQuestion(text),
              ToolRoutingHints.readSource(text) == nil,
              !ToolRoutingHints.relativeDate(text) || translation,
              !ToolRoutingHints.browserInteraction(text), !ToolRoutingHints.desktopInteraction(text), !ToolCatalog.hasAction(in: text),
              !matches(#"https?://|搜索|搜尋|查找|查一下|读取|讀取|打开|打開|保存|写入|寫入|运行|運行|执行|執行|发送|發送|\b(?:search|look up|read from|open|save|send|execute|run)\b"#) else { return nil }
        // An unqualified "translate"/"翻译一下" can be a continuation. Quoted source
        // material, stripped by TaskInstructions, is still present in the actual request.
        if text == request.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           matches(#"^(?:请|請|帮我|幫我|please )?(?:翻[译譯]|解释|解釋|translate|explain)(?:一下)?[。.!！?？]?$"#) { return nil }
        return Self(domains: [.conversation])
    }

    func isIndependentChat(query: String, input: TurnRoutingInput) -> Bool {
        domains == [.conversation] && !input.hasAttachments && !ToolRoutingHints.dependsOnHistory(query)
            && !ToolRoutingHints.currentDateQuestion(query) && !ToolRoutingHints.browserInteraction(query)
    }

    static func fallback(query: String, hasAudio: Bool = false) -> Self? {
        if !hasAudio, let question = textQuestion(query) { return question }
        return ToolCatalog.hasAction(in: query) || ToolRoutingHints.desktopInteraction(query) || hasAudio || ToolRoutingHints.browserInteraction(query) || ToolRoutingHints.vagueReference(query)
            ? Self(domains: [.unknown]) : nil
    }

    static let coreTools: Set<String> = ["ask_user"]
    private static let starters: Set<String> = [
        "files_list", "files_read", "files_read_range", "repo_search", "project_inspect",
        "knowledge_search", "mail_search", "mail_read", "mail_list", "web_search", "web_fetch",
        "browser_list", "browser_open", "browser_read", "reminders_list", "reminders_create",
        "notes_search", "notes_list", "apps_schema", "apps_prepare"
    ]

    /// Caps direct schema cost while keeping every other registered tool discoverable.
    func directToolNames(definitions: [ToolDefinition], query: String, companions: Set<String> = [],
                         recommendedAgentToolNames: [String] = [], schemaBudget: Int = 4_096) -> Set<String> {
        // Recommendations cannot add capabilities: resolve only registered agent definitions.
        let registeredNames = Set(definitions.map(\.name))
        let recommended = ToolCatalog.orderedNames([], recommendedAgentToolNames.filter {
            $0.hasPrefix("agent_") && registeredNames.contains($0)
        }).prefix(2)
        if companions.isEmpty, recommended.isEmpty, ToolRoutingHints.vagueReference(query) {
            guard let ask = definitions.first(where: { $0.name == "ask_user" }),
                  TokenEstimator.estimate(messages: [], tools: [ask, ToolSearchTool.schema, ToolInvokeTool().definition]) <= schemaBudget else { return [] }
            return ["ask_user"]
        }
        let browser = ToolRoutingHints.browserInteraction(query)
        let recommendsExecution = !browser || ToolRoutingHints.explicitExecution(query)
        let requestsShell = ToolRoutingHints.requestsShellExecution(query)
        let dateQuestion = ToolRoutingHints.currentDateQuestion(query)
        let request = String(query.prefix(4_000)).lowercased()
        let words = KnowledgeRanker.tokenize(request)
        let matching = definitions.compactMap { tool -> (String, Int)? in
            // General Shell is selected below from the directive, never from a domain score.
            guard tool.name != "shell_run" else { return nil }
            guard recommendsExecution || !ToolRoutingHints.executionTools.contains(tool.name) else { return nil }
            let alias = ToolCatalog.aliasScore(name: tool.name, query: request)
            guard alias > 0 || recommended.contains(tool.name) || domains.contains(where: { $0.matches(tool: tool.name) }) else { return nil }
            let text = (tool.name + " " + tool.description).lowercased()
            let score = words.reduce(Self.starters.contains(tool.name) ? 20 : 0) {
                $0 + (text.contains($1) ? min(12, $1.count) : 0)
            }
            return (tool.name, alias * 10 + score)
        }.sorted { $0.1 == $1.1 ? $0.0 < $1.0 : $0.1 > $1.1 }
        let chatOnly = domains.isSubset(of: [.conversation, .unknown]) && matching.isEmpty && !browser && !dateQuestion
        let time = !domains.isDisjoint(with: [.mail, .web, .browser, .reminders, .scheduling])
            || (!chatOnly && ToolRoutingHints.relativeDate(query)) || dateQuestion
        var priority = (chatOnly ? [] : Self.coreTools).union(browser ? ToolRoutingHints.browserEntries : [])
            .union(time ? ["get_current_time"] : []).union(companions)
        if ToolRoutingHints.desktopInteraction(query) || ToolCatalog.aliasScore(name: "computer_launch", query: request) > 0 ||
            ToolCatalog.aliasScore(name: "computer_observe", query: request) > 0 ||
            ToolCatalog.aliasScore(name: "computer_settings", query: request) > 0 {
            priority.formUnion(EngineHostCapabilities.computerToolNames)
        }
        if requestsShell { priority.insert("shell_run") } else { priority.remove("shell_run") }
        if domains.contains(.files), ToolRoutingHints.attachmentReference(query) == .image {
            priority.insert("ocr_recognize")
        }
        let byName = Dictionary(definitions.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
        var names = Set<String>()
        var remaining = schemaBudget - TokenEstimator.estimate(messages: [], tools: [ToolSearchTool.schema, ToolInvokeTool().definition])
        var domainCount = 0
        for name in priority.sorted() + Array(recommended) + matching.map(\.0) where !names.contains(name) {
            guard let definition = byName[name], priority.contains(name) || domainCount < 12 else { continue }
            let cost = TokenEstimator.estimate(messages: [], tools: [definition])
            guard cost <= remaining else { continue }
            remaining -= cost
            names.insert(name)
            if !priority.contains(name) { domainCount += 1 }
        }
        return names
    }

    func selectedSkills(from candidates: [Skill], preferred: Set<String>, query: String) -> [Skill] {
        // The model never selects IDs or activates skills. Rank only current-space metadata.
        let query = query.lowercased()
        let candidates = candidates.filter { $0.isEnabled && !$0.name.isEmpty }
        let pinned = candidates.filter {
            preferred.contains($0.name) || query.contains($0.name.lowercased())
                || (!$0.alias.isEmpty && query.contains($0.alias.lowercased()))
        }
        guard !domains.isSubset(of: [.conversation, .unknown]) else { return pinned }
        let words = KnowledgeRanker.tokenize(query)
        let domainWords = KnowledgeRanker.tokenize(domains.map(\.description).joined(separator: " "))
        func score(_ skill: Skill) -> Int {
            let text = (skill.name + " " + skill.alias + " " + skill.description).lowercased()
            return words.reduce(0) { $0 + (text.contains($1) ? 4 * min(12, $1.count) : 0) }
                + domainWords.reduce(0) { $0 + (text.contains($1) ? min(12, $1.count) : 0) }
        }
        let pinnedNames = Set(pinned.map(\.name))
        let ranked = candidates.filter { !pinnedNames.contains($0.name) && score($0) > 0 }
            .sorted { score($0) != score($1) ? score($0) > score($1) : $0.name < $1.name }
        let selected = pinnedNames.union(ranked.prefix(max(0, 3 - pinned.count)).map(\.name))
        return candidates.filter { selected.contains($0.name) }
    }
}

/// The helper retains the public few-shot prefix and clears each private suffix before replying.
struct LocalIntentRouter: IntentClassifying {
    private static let worker = IdleExpiringProcessWorker(label: "com.agroom.intent")
    enum Failure: Error { case invalidOutput, inferenceFailed }
    let modelURL: URL
    let executableURL: URL

    func classifyIntent(_ query: String, timeout: TimeInterval) async throws -> String? {
        try await classify(query: query, timeout: timeout)?.domains.first?.rawValue
    }

    static func available(settings: LocalIntentRoutingSettings = .load()) -> Self? {
        guard settings.isEnabled else { return nil }
        let model = URL(fileURLWithPath: settings.modelPath).standardizedFileURL.resolvingSymlinksInPath()
        guard model.pathExtension.lowercased() == "gguf", FileManager.default.isReadableFile(atPath: model.path),
              let handle = try? FileHandle(forReadingFrom: model) else { return nil }
        defer { try? handle.close() }
        guard (try? handle.read(upToCount: 4)) == Data("GGUF".utf8),
              let executable = bundledExecutableURL() else { return nil }
        return Self(modelURL: model, executableURL: executable)
    }

    static func bundledExecutableURL() -> URL? {
        // The helpers share the same pinned, signed llama.cpp libraries.
        LocalKnowledgeEmbedder.bundledExecutableURL()?
            .deletingLastPathComponent().appendingPathComponent("llama-intent")
            .flatMapExistingExecutable()
    }

    func classify(query: String, timeout: TimeInterval = 8) async throws -> LocalIntentRoute? {
        try Task.checkCancellation()
        guard !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              query.count <= 4_000, timeout > 0 else { return nil }
        let prefix = Self.promptPrefix
        let suffix = Self.prompt(query: query).utf8.dropFirst(prefix.utf8.count)
        // Post-escape byte bound also covers one-token-per-byte input and the fixed prefix.
        guard suffix.count <= 1_500 else { return nil }
        let identity = try FileIdentityStamp.read(modelURL).fingerprint
        let config = IdleExpiringProcessWorker.Configuration(executable: executableURL, model: modelURL,
            identity: identity, prefix: Data(prefix.utf8))
        let replies = try await Self.worker.request([Data(suffix)],
            configuration: config, timeout: min(8, timeout), limit: 4096)
        try Task.checkCancellation()
        guard let data = replies.first, let output = String(data: data, encoding: .utf8) else { throw Failure.invalidOutput }
        return try Self.decode(output)
    }

    private static func escaped(_ request: String) -> String {
        // Keep natural-language requests readable without allowing injected ChatML boundaries.
        request.replacingOccurrences(of: "<", with: "\\u003c")
            .replacingOccurrences(of: ">", with: "\\u003e")
    }
    private static let promptPrefix: String = {
        let domains = LocalIntentDomain.allCases.map { "\($0.rawValue): \($0.description)" }.joined(separator: "\n")
        let system = "Classify the primary intent of the final user request. Return only a JSON object with one key domain. "
            + "Do not answer or perform the task. Choose unknown when references lack context. "
            + "Choose conversation for ordinary chat without tool needs. Choose coding for fixing software bugs or compile/build errors. "
            + "Choose execution only for explicit shell/Python execution.\nAllowed domains:\n" + domains
        let examples: [(String, LocalIntentDomain)] = [
            ("谢谢你的帮助", .conversation), ("查看收件箱", .mail),
            ("查找知识库中的旅游资料", .knowledge), ("给这个函数写单元测试", .coding),
            ("修正应用程序的构建失败", .coding), ("列出下载目录的子文件夹", .files),
            ("添加一个周五到期的待办事项", .reminders), ("查网络上关于火星的资料", .web),
            ("用已有技能做一个教程", .skills), ("把那个弄一下", .unknown)
        ]
        let demonstrations = examples.map { request, domain in
            "<|im_start|>user\n" + escaped(request) + "<|im_end|>\n<|im_start|>assistant\n"
                + "{\"domain\":\"\(domain.rawValue)\"}<|im_end|>\n"
        }.joined()
        return "<|startoftext|><|im_start|>system\n" + system + "<|im_end|>\n" + demonstrations
    }()

    static func prompt(query: String) -> String {
        promptPrefix + "<|im_start|>user\n" + escaped(query) + "<|im_end|>\n<|im_start|>assistant\n"
    }

    static func decode(_ output: String) throws -> LocalIntentRoute? {
        struct Payload: Decodable { let domain: LocalIntentDomain }
        guard output.utf8.count <= 4_096, let data = output.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              Set(object.keys) == ["domain"],
              let payload = try? JSONDecoder().decode(Payload.self, from: data) else {
            throw Failure.invalidOutput
        }
        guard payload.domain != .unknown else { return nil }
        return LocalIntentRoute(domains: [payload.domain])
    }
}

private extension URL {
    func flatMapExistingExecutable() -> URL? {
        FileManager.default.isExecutableFile(atPath: path) ? self : nil
    }
}
