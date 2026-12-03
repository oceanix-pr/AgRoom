import Foundation

public struct TeamExecutionStatistic: Sendable, Equatable, Identifiable {
    public var id: TeamWorkflow { workflow }
    public let workflow: TeamWorkflow
    public let attempts: Int
    public let completed: Int
    public let medianTokens: Int
    public let medianSeconds: Double
}

struct TeamExecutionSample: Sendable {
    let workflow: TeamWorkflow
    let completed: Bool
    let tokens: Int
    let seconds: Double

    static func summarize(_ samples: [Self]) -> [TeamExecutionStatistic] {
        TeamWorkflow.allCases.compactMap { workflow in
            let runs = samples.filter { $0.workflow == workflow }
            guard !runs.isEmpty else { return nil }
            let tokens = runs.map { min(Int(Int32.max), max(0, $0.tokens)) }.sorted()
            let seconds = runs.map { $0.seconds.isFinite ? min(31_536_000, max(0, $0.seconds)) : 0 }.sorted()
            let lower = (runs.count - 1) / 2, upper = runs.count / 2
            return TeamExecutionStatistic(workflow: workflow, attempts: runs.count,
                completed: runs.filter(\.completed).count,
                medianTokens: tokens[lower] + (tokens[upper] - tokens[lower]) / 2,
                medianSeconds: seconds[lower] / 2 + seconds[upper] / 2)
        }
    }
}
