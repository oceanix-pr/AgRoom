import Foundation

// MARK: - Skill Tool Declaration

/// `allowed-tools` 的四种状态必须区分，不能把“未声明”和“显式空集合”都当成空串：
/// - undeclared：继承父级工具面；
/// - explicitEmpty：只保留技能导航工具（skill_load / skill_file）；
/// - valid：与当前工具面求交集；
/// - invalid：声明无法解析，按空集合处理并报错，绝不恢复全部工具。
public enum SkillToolDeclaration: Sendable, Equatable {
    case undeclared
    case explicitEmpty
    case valid(Set<String>)
    case invalid(String)

    public init(rawValue: String) {
        let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            self = .undeclared
            return
        }
        if trimmed == "[]" {
            self = .explicitEmpty
            return
        }
        // 允许 YAML 常见的方括号数组与引号，但内部仍必须是逗号/空白分隔的工具名。
        var normalized = trimmed
        if normalized.hasPrefix("[") && normalized.hasSuffix("]") {
            normalized = String(normalized.dropFirst().dropLast())
        }
        let names = normalized
            .split(whereSeparator: { $0 == "," || $0.isWhitespace })
            .map { token -> String in
                var value = String(token).trimmingCharacters(in: .whitespaces)
                if value.count >= 2,
                   (value.hasPrefix("\"") && value.hasSuffix("\""))
                    || (value.hasPrefix("'") && value.hasSuffix("'")) {
                    value = String(value.dropFirst().dropLast())
                }
                return value
            }
            .filter { !$0.isEmpty }
        guard !names.isEmpty else {
            self = .explicitEmpty
            return
        }
        let pattern = "^[a-z0-9_][a-z0-9_-]*$"
        if let bad = names.first(where: {
            $0.range(of: pattern, options: .regularExpression) == nil
        }) {
            self = .invalid("invalid tool name '\(bad)'")
            return
        }
        self = .valid(Set(names))
    }

    public var names: Set<String>? {
        switch self {
        case .undeclared: return nil
        case .explicitEmpty: return []
        case .valid(let names): return names
        case .invalid: return []
        }
    }

    public var errorDescription: String? {
        if case .invalid(let reason) = self { return reason }
        return nil
    }
}

// MARK: - Skill（Anthropic Agent Skills 标准）

/// 技能模型，符合 Anthropic Agent Skills 标准：
/// - name：小写字母/数字/连字符，最长 64 字符（对应 SKILL.md frontmatter 的 name）
/// - description：说明技能做什么、何时使用，最长 1024 字符
/// - content：SKILL.md 正文（Markdown 指令），调度 Agent 按渐进式披露加载
/// - allowedTools：Anthropic 标准的 allowed-tools 字段（可选）
public struct Skill: Codable, Identifiable, Equatable, Sendable {
    public enum Constants {
        public static let nameLimit = 64
        public static let descriptionLimit = 1024
    }
    public let id: UUID
    public var name: String
    /// 显示别名（frontmatter alias 字段）：不限语言（可中文），供列表/搜索展示；
    /// name 仍受 Anthropic slug 标准约束
    public var alias: String
    public var description: String
    /// SKILL.md 正文：给模型的 Markdown 指令
    public var content: String
    public var allowedTools: String
    /// 参数化变量（frontmatter variables 字段，逗号分隔）：正文中以 {{变量名}} 占位，
    /// skill_load 后由调度 Agent 按当前对话上下文填空，技能保持通用可复用
    public var variables: [String]
    /// 技能工作区（frontmatter workspace-folder 字段）：
    /// 指定受管文件区内的文件夹路径时，技能加载后 files_* 写类工具只能操作该文件夹内；
    /// nil = 未指定，写操作落默认工作区（work → workspace / personal → privatespace）
    public var workspaceFolder: String?
    /// 可选产物契约（frontmatter outputs 字段，逗号分隔的技能包内相对路径）：
    /// 声明本轮运行后必须存在的产物文件。引擎据此判定「已完成 / 未完成」——
    /// 只依据实际执行回执与文件校验，不从模型自然语言里猜路径。
    public var outputs: [String]
    /// 产物必需字段（frontmatter output-required-fields 字段，逗号分隔）：
    /// 对 `.json` 产物进一步校验顶层必需字段（参数提取类技能的参数表契约）。
    public var outputRequiredFields: [String]
    /// Optional JSON Schema subset for the structured `parameters` script input.
    public var inputSchema: String?
    /// Relative scratch JSON path -> JSON Schema subset.
    public var outputSchemas: [String: String]
    /// Opaque unknown frontmatter values, retained when editing or rewriting.
    public var extraFrontmatter: [String: String]
    public var isEnabled: Bool
    public var createdAt: Date
    public var updatedAt: Date

    public init(
        id: UUID = UUID(),
        name: String,
        alias: String = "",
        description: String = "",
        content: String = "",
        allowedTools: String = "",
        variables: [String] = [],
        workspaceFolder: String? = nil,
        outputs: [String] = [],
        outputRequiredFields: [String] = [],
        inputSchema: String? = nil,
        outputSchemas: [String: String] = [:],
        extraFrontmatter: [String: String] = [:],
        isEnabled: Bool = true
    ) {
        self.id = id
        self.name = name
        self.alias = alias
        self.description = description
        self.content = content
        self.allowedTools = allowedTools
        self.variables = variables
        self.workspaceFolder = workspaceFolder
        self.outputs = outputs
        self.outputRequiredFields = outputRequiredFields
        self.inputSchema = inputSchema
        self.outputSchemas = outputSchemas
        self.extraFrontmatter = extraFrontmatter
        self.isEnabled = isEnabled
        self.createdAt = Date()
        self.updatedAt = Date()
    }

    // MARK: - Display

    /// 外显名称：优先 alias（不限语言、人类可读，如中文），无 alias 时回退 name（slug）
    public var displayName: String {
        let trimmedAlias = alias.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmedAlias.isEmpty ? name : trimmedAlias
    }

    /// Generation formats in older models omit these fields. Keep constraints unless a replacement is supplied.
    func preservingMetadata(from original: Skill) -> Skill {
        var value = self
        if value.workspaceFolder == nil { value.workspaceFolder = original.workspaceFolder }
        if value.allowedTools.isEmpty { value.allowedTools = original.allowedTools }
        if value.inputSchema == nil { value.inputSchema = original.inputSchema }
        if value.outputs.isEmpty { value.outputs = original.outputs }
        if value.outputRequiredFields.isEmpty { value.outputRequiredFields = original.outputRequiredFields }
        if value.outputSchemas.isEmpty { value.outputSchemas = original.outputSchemas }
        value.extraFrontmatter = original.extraFrontmatter.merging(value.extraFrontmatter) { _, proposed in proposed }
        return value
    }

    // MARK: - Validation

    /// Anthropic 标准：小写字母/数字/连字符，1-64 字符
    public var isNameValid: Bool { Self.isValidName(name) }

    public static func isValidName(_ name: String) -> Bool {
        let bytes = name.utf8
        guard !bytes.isEmpty, bytes.prefix(Constants.nameLimit + 1).count <= Constants.nameLimit else { return false }
        var afterHyphen = true
        for byte in bytes {
            if byte == 45 { guard !afterHyphen else { return false }; afterHyphen = true }
            else if (97...122).contains(byte) || (48...57).contains(byte) { afterHyphen = false }
            else { return false }
        }
        return !afterHyphen
    }

    public var isDescriptionValid: Bool {
        description.count <= Constants.descriptionLimit
    }

    public var isValid: Bool { isNameValid && isDescriptionValid }

    /// 将任意显示名转为符合标准的 slug
    public static func slugify(_ raw: String) -> String {
        let mapped = raw
            .lowercased()
            .map { char -> Character in
                if char.isASCII, char.isLetter || char.isNumber { return char }
                return "-"
            }
        let collapsed = String(mapped)
            .split(separator: "-")
            .joined(separator: "-")
        return String(collapsed.prefix(Constants.nameLimit))
    }

    // MARK: - Legacy Migration

    enum CodingKeys: String, CodingKey {
        case id, name, alias, description, content, allowedTools, variables, workspaceFolder
        case outputs, outputRequiredFields, inputSchema, outputSchemas, extraFrontmatter
        case isEnabled, createdAt, updatedAt
        // 旧版字段（type/config），仅用于读取迁移
        case type, config
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        alias = try container.decodeIfPresent(String.self, forKey: .alias) ?? ""
        description = try container.decode(String.self, forKey: .description)
        isEnabled = try container.decode(Bool.self, forKey: .isEnabled)
        createdAt = try container.decode(Date.self, forKey: .createdAt)
        updatedAt = try container.decode(Date.self, forKey: .updatedAt)
        allowedTools = try container.decodeIfPresent(String.self, forKey: .allowedTools) ?? ""
        variables = try container.decodeIfPresent([String].self, forKey: .variables) ?? []
        // 旧数据无此字段解码为 nil（未指定工作区，走默认工作区）
        workspaceFolder = try container.decodeIfPresent(String.self, forKey: .workspaceFolder)
        // 旧数据无产物契约：空集合 = 不声明，不参与完成判定
        outputs = try container.decodeIfPresent([String].self, forKey: .outputs) ?? []
        outputRequiredFields = try container.decodeIfPresent([String].self, forKey: .outputRequiredFields) ?? []
        inputSchema = try container.decodeIfPresent(String.self, forKey: .inputSchema)
        outputSchemas = try container.decodeIfPresent([String: String].self, forKey: .outputSchemas) ?? [:]
        extraFrontmatter = try container.decodeIfPresent([String: String].self, forKey: .extraFrontmatter) ?? [:]

        if let content = try container.decodeIfPresent(String.self, forKey: .content) {
            self.content = content
            return
        }

        // 旧版数据迁移：promptInjection 的 config["prompt"] → content；
        // apiCall 的 HTTP 配置转写为自然语言指令，保证旧技能不静默丢失
        let legacyType = try container.decodeIfPresent(String.self, forKey: .type) ?? ""
        let config = try container.decodeIfPresent([String: String].self, forKey: .config) ?? [:]
        if legacyType == "apiCall" {
            let method = (config["method"] ?? "GET").uppercased()
            let url = config["url"] ?? ""
            var text = "Call the external API with HTTP \(method) \(url)."
            if let body = config["body"], !body.isEmpty {
                text += "\nRequest body template:\n\(body)"
            }
            content = text
        } else {
            content = config["prompt"] ?? ""
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(name, forKey: .name)
        try container.encode(alias, forKey: .alias)
        try container.encode(description, forKey: .description)
        try container.encode(content, forKey: .content)
        try container.encode(allowedTools, forKey: .allowedTools)
        try container.encode(variables, forKey: .variables)
        try container.encodeIfPresent(workspaceFolder, forKey: .workspaceFolder)
        try container.encode(outputs, forKey: .outputs)
        try container.encode(outputRequiredFields, forKey: .outputRequiredFields)
        try container.encodeIfPresent(inputSchema, forKey: .inputSchema)
        try container.encode(outputSchemas, forKey: .outputSchemas)
        try container.encode(extraFrontmatter, forKey: .extraFrontmatter)
        try container.encode(isEnabled, forKey: .isEnabled)
        try container.encode(createdAt, forKey: .createdAt)
        try container.encode(updatedAt, forKey: .updatedAt)
    }
}

// MARK: - SkillDocument（SKILL.md 编解码）

/// SKILL.md 文档编解码：YAML frontmatter + Markdown 正文
/// 兼容 Anthropic Agent Skills 文件格式，可导入/导出互通
public enum SkillDocument {
    public enum DocumentError: Error, Equatable, LocalizedError {
        case missingFrontmatter
        case missingName
        case invalidField(String)

        public var errorDescription: String? {
            switch self {
            case .missingFrontmatter: return "SKILL.md must start with YAML frontmatter (--- ... ---)"
            case .missingName: return "SKILL.md frontmatter must contain a 'name' field"
            case .invalidField(let field): return "Unsupported, duplicate or malformed SKILL.md field: \(field)"
            }
        }
    }

    /// Parses the supported YAML subset and retains unknown fields without interpreting them.
    public static func parse(_ text: String) throws -> Skill {
        guard text.utf8.count <= 512 * 1024 else { throw DocumentError.invalidField("frontmatter size") }
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n")
            .trimmingCharacters(in: CharacterSet(charactersIn: "\u{FEFF}").union(.whitespacesAndNewlines))
        let lines = normalized.components(separatedBy: "\n")
        guard lines.first?.trimmingCharacters(in: .whitespaces) == "---",
              let close = lines.indices.dropFirst().first(where: { lines[$0].hasPrefix("---") && lines[$0].trimmingCharacters(in: .whitespaces) == "---" }) else {
            throw DocumentError.missingFrontmatter
        }
        let parsed = try SkillFrontmatter.fields(Array(lines[1..<close]))
        let fields = Dictionary(uniqueKeysWithValues: parsed.map { ($0.key, $0) })
        func scalar(_ key: String) throws -> String {
            try fields[key].map(SkillFrontmatter.scalar) ?? ""
        }
        func list(_ key: String) throws -> [String] {
            try fields[key].map(SkillFrontmatter.list) ?? []
        }
        let name = try scalar("name")
        guard !name.isEmpty else { throw DocumentError.missingName }
        let workspace = try scalar("workspace-folder")
        let allowed: String
        if let field = fields["allowed-tools"] {
            let tools = try SkillFrontmatter.list(field).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
            allowed = tools.isEmpty ? "[]" : tools.joined(separator: ", ")
        } else { allowed = "" }
        let input = try scalar("input-schema")
        if fields["input-schema"] != nil, input.isEmpty { throw DocumentError.invalidField("input-schema") }
        if !input.isEmpty { try SkillJSONContract.validateDefinition(input, input: true) }
        let schemaMap = try scalar("output-schemas")
        if fields["output-schemas"] != nil, schemaMap.isEmpty { throw DocumentError.invalidField("output-schemas") }
        var outputSchemas: [String: String] = [:]
        if !schemaMap.isEmpty {
            guard let map = try JSONSerialization.jsonObject(with: Data(schemaMap.utf8)) as? [String: Any] else {
                throw DocumentError.invalidField("output-schemas")
            }
            for (path, definition) in map {
                let json = try SkillJSONContract.encode(definition)
                try SkillJSONContract.validateDefinition(json)
                guard SkillJSONContract.validOutputPath(path) else {
                    throw DocumentError.invalidField("output-schemas")
                }
                outputSchemas[path] = json
            }
        }
        return Skill(name: name, alias: try scalar("alias"), description: try scalar("description"),
            content: lines.dropFirst(close + 1).drop(while: { $0.isEmpty }).joined(separator: "\n"),
            allowedTools: allowed, variables: try list("variables"),
            workspaceFolder: workspace.isEmpty ? nil : workspace,
            outputs: try list("outputs"), outputRequiredFields: try list("output-required-fields"),
            inputSchema: input.isEmpty ? nil : input, outputSchemas: outputSchemas,
            extraFrontmatter: Dictionary(uniqueKeysWithValues: parsed.filter { !SkillFrontmatter.known.contains($0.key) }.map { ($0.key, $0.preserved) }))
    }

    /// 序列化为 SKILL.md 文本（可保存为文件与其他工具互通）
    public static func render(_ skill: Skill) -> String {
        var lines = ["---"]
        lines.append("name: \(skill.name)")
        if !skill.alias.isEmpty {
            lines.append("alias: \(yamlQuote(skill.alias))")
        }
        if !skill.description.isEmpty {
            lines.append("description: \(yamlQuote(skill.description))")
        }
        if skill.allowedTools == "[]" {
            lines.append("allowed-tools: []")
        } else if !skill.allowedTools.isEmpty {
            lines.append("allowed-tools: \(yamlQuote(skill.allowedTools))")
        }
        if !skill.variables.isEmpty {
            lines.append("variables: \(jsonList(skill.variables))")
        }
        if let folder = skill.workspaceFolder, !folder.isEmpty {
            lines.append("workspace-folder: \(yamlQuote(folder))")
        }
        if !skill.outputs.isEmpty {
            lines.append("outputs: \(jsonList(skill.outputs))")
        }
        if !skill.outputRequiredFields.isEmpty {
            lines.append("output-required-fields: \(jsonList(skill.outputRequiredFields))")
        }
        if let input = skill.inputSchema { lines.append("input-schema: \(yamlQuote(input))") }
        if !skill.outputSchemas.isEmpty {
            let objects = skill.outputSchemas.mapValues { (try? JSONSerialization.jsonObject(with: Data($0.utf8))) ?? NSNull() }
            let json = (try? SkillJSONContract.encode(objects)) ?? "null"
            lines.append("output-schemas: \(yamlQuote(json))")
        }
        for key in skill.extraFrontmatter.keys.sorted() {
            if let raw = skill.extraFrontmatter[key], let line = SkillFrontmatter.preservedLine(key: key, raw: raw) { lines.append(line) }
        }
        lines.append("---")
        lines.append("")
        lines.append(skill.content)
        return lines.joined(separator: "\n")
    }

    private static func yamlQuote(_ value: String) -> String { SkillFrontmatter.quote(value) }

    private static func jsonList(_ values: [String]) -> String {
        String(decoding: (try? JSONEncoder().encode(values)) ?? Data("[]".utf8), as: UTF8.self)
    }
}
