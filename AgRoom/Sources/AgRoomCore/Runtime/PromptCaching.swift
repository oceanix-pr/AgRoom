import CryptoKit
import Foundation

/// Provider defaults remain available for workloads without reusable prefixes.
public enum PromptCachePolicy: String, Codable, Sendable, CaseIterable {
    case automatic
    case providerDefault
}

/// Ephemeral compatibility observations contain no prompts or credentials.
struct RejectedPromptCaching: Hashable, Sendable {
    let provider: UUID
    let endpoint: String
    let space: AppSpace?
    let model: String

    private final class Cache: @unchecked Sendable {
        let lock = NSLock()
        var entries = Set<RejectedPromptCaching>()
    }
    private static let cache = Cache()

    var observed: Bool { Self.cache.lock.withLock { Self.cache.entries.contains(self) } }

    func remember() {
        Self.cache.lock.withLock {
            if Self.cache.entries.count >= 256 { Self.cache.entries.removeAll() }
            Self.cache.entries.insert(self)
        }
    }
}

extension CloudProvider {
    func cacheCompatibility(_ config: LLMConfig) -> RejectedPromptCaching? {
        guard promptCachingEnabled, config.promptCachePolicy == .automatic,
              let url = URL(string: endpoint), url.scheme == "https" else { return nil }
        let host = url.host?.lowercased() ?? ""
        guard wireProtocol(for: config) == .anthropicMessages ||
                (optimizedCacheScope(config) != nil && (host == "api.openai.com" || host.hasSuffix(".openai.azure.com"))) else { return nil }
        return .init(provider: providerID, endpoint: endpoint, space: ProviderRequestContext.current?.space ?? transportSpace,
                     model: requestModel(config))
    }

    func rejectsPromptCaching(_ message: String, config: LLMConfig) -> Bool {
        if wireProtocol(for: config) == .anthropicMessages {
            return message.contains("cache_control") ||
                message.range(of: #"\bsystem\b.{0,80}(?:must be (?:a )?string|expected (?:a )?string|valid string|array.{0,30}(?:unsupported|not supported)|invalid type.{0,30}string)"#, options: .regularExpression) != nil
        }
        return message.contains("prompt_cache_key") ||
            (usesExplicitCacheBoundaries(config) && message.contains("prompt_cache_options"))
    }

    private func optimizedCacheScope(_ config: LLMConfig) -> AppSpace? {
        guard promptCachingEnabled, config.promptCachePolicy == .automatic else { return nil }
        return ProviderRequestContext.current?.space
    }

    /// Official Responses API introduced explicit boundaries with GPT-5.6.
    /// Similar model names on gateways do not establish support for these fields.
    func usesExplicitCacheBoundaries(_ config: LLMConfig) -> Bool {
        guard optimizedCacheScope(config) != nil,
              URL(string: endpoint)?.host?.lowercased() == "api.openai.com",
              wireProtocol(for: config) == .responses else { return false }
        let components = requestModel(config).lowercased().split(separator: "-")
        guard components.first == "gpt", components.count > 1 else { return false }
        let version = components[1].split(separator: ".")
        guard let major = version.first.flatMap({ Int($0) }) else { return false }
        if major >= 6 { return true }
        return major == 5 && version.count > 1 && (Int(version[1]) ?? 0) >= 6
    }

    func applyPromptCaching(to body: inout [String: Any], config: LLMConfig) {
        guard promptCachingEnabled, config.promptCachePolicy == .automatic,
              let url = URL(string: endpoint), url.scheme == "https" else { return }
        let host = url.host?.lowercased() ?? ""
        let supportsRoutingKey = host == "api.openai.com" || host.hasSuffix(".openai.azure.com")
        if supportsRoutingKey, wireProtocol(for: config) != .anthropicMessages {
            guard let space = optimizedCacheScope(config) else { return }
            // Routing/accounting keys stay separate by space and contain no business data.
            let metadata = ProviderRequestContext.current
            let scope = metadata?.parentRunID == nil ? metadata?.sessionID ?? metadata?.runID : metadata?.runID
            let identity = [space.rawValue, providerID.uuidString, scope?.uuidString ?? ""].joined(separator: "/")
            let digest = SHA256.hash(data: Data(identity.utf8)).prefix(20).map { String(format: "%02x", $0) }.joined()
            body["prompt_cache_key"] = "agroom-" + digest
            if usesExplicitCacheBoundaries(config) {
                body["prompt_cache_options"] = ["mode": "implicit", "ttl": "30m"]
            }
        } else if wireProtocol(for: config) == .anthropicMessages {
            let marker = ["type": "ephemeral"]
            if var tools = body["tools"] as? [[String: Any]], !tools.isEmpty {
                tools[tools.count - 1]["cache_control"] = marker
                body["tools"] = tools
            }
            if let rules = body["system"] as? String, !rules.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                body["system"] = [["type": "text", "text": rules, "cache_control": marker]]
            }
            if var messages = body["messages"] as? [[String: Any]],
               let last = messages.lastIndex(where: { $0["role"] as? String == "user" }) {
                if let text = messages[last]["content"] as? String, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    messages[last]["content"] = [["type": "text", "text": text, "cache_control": marker]]
                } else if var blocks = messages[last]["content"] as? [[String: Any]],
                          let index = blocks.lastIndex(where: { block in
                              switch block["type"] as? String {
                              case "text": return !(block["text"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                              case "image", "document", "tool_result": return true
                              default: return false
                              }
                          }) {
                    blocks[index]["cache_control"] = marker
                    messages[last]["content"] = blocks
                }
                body["messages"] = messages
            }
        }
    }
}
