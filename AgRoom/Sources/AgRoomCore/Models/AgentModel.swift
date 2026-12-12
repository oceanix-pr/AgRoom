import Foundation

// MARK: - Agent

/// 智体（子 Agent）模型：存在于单一空间内，可被调度 Agent 编排调用
public struct Agent: Codable, Identifiable, Equatable, Sendable {
    public enum SkillAccessMode: String, Codable, CaseIterable, Sendable {
        case all
        case selected
        case noSkills = "none"
    }

    public let id: UUID
    public var name: String
    /// 昵称（选填）：UI 与委派名册中的显示名；空则显示 name
    public var nickname: String
    public var icon: String
    public var description: String
    /// 智体的系统提示词（人设/职责），编辑页以「简介」呈现
    public var systemPrompt: String
    /// 性格设定（空 = 未设置）：影响语气与开场问候；可选值见 personalities
    public var personality: String
    /// 说话风格设定（空 = 未设置）：影响表达方式；可选值见 speakingStyles
    public var speakingStyle: String
    /// 独立提供商；nil 继承本轮主调度提供商。身份只引用全局配置，不保存凭据。
    public var providerID: UUID?
    /// 指定模型（空则用所选提供商默认模型）
    public var modelName: String
    /// 委派任务给该智体时，是否自动附带知识库相关条目（按智体开关，P2）
    public var knowledgeEnabled: Bool
    public var isEnabled: Bool
    /// 技能范围由独立模式表达，取消最后一个勾选不会扩大为全部技能。
    public var skillAccessMode: SkillAccessMode
    /// selected 模式允许的技能名；all / none 模式不使用此名单。
    public var skillNames: [String]
    public var createdAt: Date
    public var updatedAt: Date

    /// 可选性格（产品设定的固定枚举值，中文即规范值）
    public static let personalities = ["温柔", "幽默", "有耐心", "严谨", "热情", "冷静", "体贴", "直率", "机智", "可爱"]
    /// 可选说话风格
    public static let speakingStyles = ["专业", "活泼有趣", "正式礼貌", "轻松日常", "幽默风趣", "温暖鼓励", "条理分明", "文艺优雅"]

    public init(
        id: UUID = UUID(),
        name: String,
        nickname: String = "",
        icon: String = "🤖",
        description: String = "",
        systemPrompt: String = "",
        personality: String = "",
        speakingStyle: String = "",
        modelName: String = "",
        providerID: UUID? = nil,
        knowledgeEnabled: Bool = true,
        isEnabled: Bool = true,
        skillNames: [String] = [],
        skillAccessMode: SkillAccessMode? = nil
    ) {
        self.id = id
        self.name = name
        self.nickname = nickname
        self.icon = icon
        self.description = description
        self.systemPrompt = systemPrompt
        self.personality = personality
        self.speakingStyle = speakingStyle
        self.modelName = modelName
        self.providerID = providerID
        self.knowledgeEnabled = knowledgeEnabled
        self.isEnabled = isEnabled
        self.skillNames = skillNames
        self.skillAccessMode = skillAccessMode ?? (skillNames.isEmpty ? .all : .selected)
        self.createdAt = Date()
        self.updatedAt = Date()
    }

    /// 显示名：昵称优先，空则用名称（列表/名册展示）
    public var displayName: String { nickname.isEmpty ? name : nickname }

    // MARK: - Codable（旧数据兼容：新增字段缺省解码）

    enum CodingKeys: String, CodingKey {
        case id, name, nickname, icon, description, systemPrompt, personality, speakingStyle, modelName
        case knowledgeEnabled, isEnabled, skillNames, skillAccessMode, createdAt, updatedAt, providerID
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        nickname = try c.decodeIfPresent(String.self, forKey: .nickname) ?? ""
        icon = try c.decode(String.self, forKey: .icon)
        description = try c.decode(String.self, forKey: .description)
        systemPrompt = try c.decode(String.self, forKey: .systemPrompt)
        personality = try c.decodeIfPresent(String.self, forKey: .personality) ?? ""
        speakingStyle = try c.decodeIfPresent(String.self, forKey: .speakingStyle) ?? ""
        modelName = try c.decode(String.self, forKey: .modelName)
        providerID = try c.decodeIfPresent(UUID.self, forKey: .providerID)
        knowledgeEnabled = try c.decode(Bool.self, forKey: .knowledgeEnabled)
        isEnabled = try c.decode(Bool.self, forKey: .isEnabled)
        skillNames = try c.decodeIfPresent([String].self, forKey: .skillNames) ?? []
        // 缺字段的旧配置保持原语义；未知的新模式失败关闭，不能隐式开放全部技能。
        if let rawMode = try c.decodeIfPresent(String.self, forKey: .skillAccessMode) {
            skillAccessMode = SkillAccessMode(rawValue: rawMode) ?? .noSkills
        } else {
            skillAccessMode = skillNames.isEmpty ? .all : .selected
        }
        createdAt = try c.decode(Date.self, forKey: .createdAt)
        updatedAt = try c.decode(Date.self, forKey: .updatedAt)
    }

    public func permitsSkill(named name: String) -> Bool {
        switch skillAccessMode {
        case .all: return true
        case .selected: return skillNames.contains(name)
        case .noSkills: return false
        }
    }

    /// 人设只影响自然语言表达，不能干扰任务格式、语言或工具协议。
    /// 未设置任何性格/风格时返回空串（不注入，行为与旧版一致）。
    public var personaPromptFragment: String {
        guard !personality.isEmpty || !speakingStyle.isEmpty else { return "" }
        var lines = ["\n\n## Persona", "Your display name: \(displayName)."]
        if !personality.isEmpty {
            lines.append("Your personality: \(personality). Let it shape your tone, word choice and warmth.")
        }
        if !speakingStyle.isEmpty {
            lines.append("Your speaking style: \(speakingStyle). Keep it consistent throughout the response.")
        }
        lines.append(
            """
            Apply this persona only to natural-language phrasing. Follow the task's requested \
            language and output format. Return delegated results directly without a greeting \
            or self-introduction. Never add persona text to JSON, code, or tool arguments.
            """
        )
        return lines.joined(separator: "\n")
    }

    /// 工具身份绑定持久 UUID：同名、中文名、长名称及改名均不会影响路由。
    public var toolName: String { Self.toolName(for: id) }

    public static func toolName(for id: UUID) -> String {
        "agent_" + id.uuidString.replacingOccurrences(of: "-", with: "").lowercased()
    }
}

// MARK: - Starter Agent Templates

/// 推荐起步智体模板：供用户在空智体库或协作编排时一键导入到当前空间，消除多智体冷启动门槛。
/// 面向模型的 systemPrompt 保持非本地化英文，名称与简介通过 UI 本地化键展示。
public struct AgentStarterTemplate: Identifiable, Sendable, Equatable {
    public let id: String
    public let icon: String
    public let nameKey: String
    public let descriptionKey: String
    public let systemPrompt: String
    public let personality: String
    public let speakingStyle: String
    public let knowledgeEnabled: Bool

    public static let starterTeam: [AgentStarterTemplate] = [
        AgentStarterTemplate(
            id: "starter-researcher",
            icon: "🔎",
            nameKey: "agents.starter.researcher.name",
            descriptionKey: "agents.starter.researcher.desc",
            systemPrompt: """
            You are a thorough Research Specialist. Your job is to gather verifiable facts, \
            inspect workspace files, search knowledge bases, and collect concrete citations \
            and evidence before drawing conclusions. Separate confirmed facts from assumptions \
            and flag missing information explicitly.
            """,
            personality: "严谨",
            speakingStyle: "条理分明",
            knowledgeEnabled: true
        ),
        AgentStarterTemplate(
            id: "starter-reviewer",
            icon: "🧭",
            nameKey: "agents.starter.reviewer.name",
            descriptionKey: "agents.starter.reviewer.desc",
            systemPrompt: """
            You are an independent Analysis & Review Specialist. Critically evaluate drafts, \
            plans, code, or proposals against the goal and acceptance criteria. Identify gaps, \
            risks, edge cases, unsupported claims, and concrete actionable revisions. Prioritize \
            accuracy and clarity over politeness.
            """,
            personality: "冷静",
            speakingStyle: "专业",
            knowledgeEnabled: true
        ),
        AgentStarterTemplate(
            id: "starter-writer",
            icon: "✍️",
            nameKey: "agents.starter.writer.name",
            descriptionKey: "agents.starter.writer.desc",
            systemPrompt: """
            You are a Synthesis & Documentation Specialist. Turn research findings and review \
            feedback into clean, well-structured deliverables (reports, summaries, specs, or \
            action plans) matched to the user's requested language and format. Preserve verified \
            evidence and clearly list open questions or next steps.
            """,
            personality: "有耐心",
            speakingStyle: "条理分明",
            knowledgeEnabled: true
        )
    ]

    public func makeAgent(localizedName: String, localizedDescription: String) -> Agent {
        Agent(
            name: localizedName,
            nickname: localizedName,
            icon: icon,
            description: localizedDescription,
            systemPrompt: systemPrompt,
            personality: personality,
            speakingStyle: speakingStyle,
            modelName: "",
            providerID: nil,
            knowledgeEnabled: knowledgeEnabled,
            isEnabled: true,
            skillNames: [],
            skillAccessMode: .all
        )
    }
}
