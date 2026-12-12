import AgRoomCore
import Foundation

@MainActor enum ComputerDiagnosticDisplay {
    static func summary(_ result: String) -> String? {
        let prefix = "Invalid tool arguments: "
        let payload = result.hasPrefix(prefix) ? result.dropFirst(prefix.count) : result[...]
        guard result.utf8.count <= 32_768, let data = payload.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let diagnosticData = (object["diagnostic"] as? [String: Any]).flatMap { try? JSONSerialization.data(withJSONObject: $0) } ?? data
        if let diagnostic = try? JSONDecoder().decode(ComputerDiagnostic.self, from: diagnosticData) {
            var parts = [L.string(diagnostic.error == InteractionError.missingAccessibility.rawValue
                ? "computer.failure.missingAccessibility" : "computer.failure." + diagnostic.reason.rawValue)]
            if let code = diagnostic.ax_error, let operation = diagnostic.ax_operation {
                parts.append(L.format("computer.failure.ax", operation, Int(code)))
            }
            if let count = diagnostic.candidate_count { parts.append(L.format("computer.failure.candidates", count)) }
            if let code = diagnostic.system_error { parts.append(L.format("computer.failure.system", code)) }
            return parts.joined(separator: "\n")
        }
        if object["error"] as? String == "expired" { return L.string("computer.failure.expired") }
        guard let error = object["error"] as? String,
              ["changedTarget", "missingAccessibility", "missingScreenRecording", "missingInputMonitoring"].contains(error) else { return nil }
        return L.string("computer.failure." + error)
    }
}

@MainActor extension DispatcherTraceEntry {
    var desktopFailureSummary: String? {
        guard !succeeded, toolName.hasPrefix("computer_") else { return nil }
        return ComputerDiagnosticDisplay.summary(resultFull ?? resultPreview)
    }
    var localizedResultPreview: String { desktopFailureSummary ?? resultPreview }
    var localizedResultDisplay: String {
        guard let summary = desktopFailureSummary else { return resultDisplay }
        return summary + "\n\n" + resultDisplay
    }
}
