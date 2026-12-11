import Foundation

@Observable
@MainActor
final class YearlyHistoryService {
    private(set) var dayStats: [Date: DayStats] = [:]
    private(set) var last30DaysActivity: [DailyActivity] = []
    private(set) var last30DaysTokens: [DailyModelTokens] = []
    private(set) var last30DaysModelBreakdown: [String: ModelTokenBreakdown] = [:]
    private(set) var isLoading = false
    private(set) var isLoaded = false

    /// Sum of the estimated daily costs over the loaded window (JSONL-derived).
    var totalCost: Double { dayStats.values.reduce(0) { $0 + $1.cost } }

    /// Number of days with recorded token usage in the loaded window.
    var trackedDays: Int { dayStats.values.filter { $0.tokens > 0 }.count }

    private let projectsDir: String

    private let modelCatalogService: ModelCatalogService?

    init(claudeDir: String = "~/.claude", modelCatalogService: ModelCatalogService? = nil) {
        self.modelCatalogService = modelCatalogService
        // claudeDir param kept for backward compat but we auto-detect all dirs in scan.
        // Store it but don't use it — allProjectsDirs() finds all dirs automatically.
        self.projectsDir = NSString(string: claudeDir).expandingTildeInPath + "/projects"
    }

    /// Loads history once (no-op if already loaded). Used for lazy first access.
    func load() async {
        guard !isLoaded else { return }
        await refresh()
    }

    /// Re-scans all projects dirs and updates the published stats.
    /// Safe to call periodically; guards against overlapping scans.
    func refresh() async {
        guard !isLoading else { return }
        isLoading = true
        let dirs = JSONLLocator.allProjectsDirectories()
        let result = await Task.detached(priority: .utility) {
            YearlyHistoryService.scanWithModels(projectsDirs: dirs)
        }.value
        modelCatalogService?.noteModels(result.models)
        dayStats = result.dayStats
        last30DaysActivity = result.activity
        last30DaysTokens = result.tokens
        last30DaysModelBreakdown = result.modelBreakdown
        isLoading = false
        isLoaded = true
    }

    // MARK: - Background scan (nonisolated)

    nonisolated static func scan(
        projectsDirs: [String]
    ) -> (dayStats: [Date: DayStats], activity: [DailyActivity], tokens: [DailyModelTokens], modelBreakdown: [String: ModelTokenBreakdown]) {
        let result = scanWithModels(projectsDirs: projectsDirs)
        return (result.dayStats, result.activity, result.tokens, result.modelBreakdown)
    }

    nonisolated static func scanWithModels(
        projectsDirs: [String]
    ) -> (dayStats: [Date: DayStats], activity: [DailyActivity], tokens: [DailyModelTokens], modelBreakdown: [String: ModelTokenBreakdown], models: Set<String>) {
        ScanProfiler.mark("Yearly.scan", "begin")
        defer { ScanProfiler.mark("Yearly.scan", "end") }
        var models = Set<String>()
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: Date())

        guard let cutoff365 = calendar.date(byAdding: .day, value: -364, to: today),
              let cutoff30  = calendar.date(byAdding: .day, value: -29,  to: today) else {
            return ([:], [], [], [:], [])
        }

        let isoFormatter = ISO8601DateFormatter()
        isoFormatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]

        // Accumulators for dayStats (365-day)
        var dayTokenMap: [Date: Int] = [:]
        var dayCostMap:  [Date: Double] = [:]

        // Accumulators for last-30-days activity
        var dayMessageCounts: [Date: Int] = [:]
        var dayToolCounts:    [Date: Int] = [:]
        var daySessionIds:    [Date: Set<String>] = [:]

        // Accumulators for last-30-days model tokens (input+output only per model)
        var dayModelTokenMap: [Date: [String: Int]] = [:]
        var model30dBreakdown: [String: ModelTokenBreakdown] = [:]

        // Deduplication
        var seenMessages: Set<String> = []

        for path in JSONLLocator.files(inProjectsDirectories: projectsDirs) {
                    guard let fileData = try? Data(contentsOf: URL(fileURLWithPath: path), options: .mappedIfSafe) else { continue }
                    ScanProfiler.recordFile(label: "Yearly.scan", path: path, bytes: fileData.count)
                    for data in JSONLLines.lines(in: fileData, containing: "\"assistant\"") {
                        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
                        else { continue }

                        // Only process assistant messages
                        guard (json["type"] as? String) == "assistant" else { continue }

                        guard let tsStr = json["timestamp"] as? String,
                              let ts = isoFormatter.date(from: tsStr) else { continue }

                        let day = calendar.startOfDay(for: ts)
                        guard day >= cutoff365 else { continue }

                        let sessionId = json["sessionId"] as? String ?? ""
                        let messageObj = json["message"] as? [String: Any]
                        let msgId = messageObj?["id"] as? String ?? ""
                        let model = messageObj?["model"] as? String ?? ""
                        models.insert(model)
                        let usageObj = messageObj?["usage"] as? [String: Any]
                        let inputTokens  = usageObj?["input_tokens"]                  as? Int ?? 0
                        let outputTokens = usageObj?["output_tokens"]                 as? Int ?? 0
                        let cacheRead    = usageObj?["cache_read_input_tokens"]       as? Int ?? 0
                        let cacheWrite   = usageObj?["cache_creation_input_tokens"]   as? Int ?? 0
                        let oneHourCacheWrite = usageObj.map(CostCalculator.oneHourCacheWrites(inUsage:)) ?? 0
                        let totalTokens  = inputTokens + outputTokens + cacheRead + cacheWrite

                        // Deduplication key: same message on same day
                        let dayEpoch = Int(day.timeIntervalSince1970)
                        let msgKey = "\(dayEpoch):\(msgId)"
                        let isDuplicate = !msgId.isEmpty && seenMessages.contains(msgKey)
                        if !msgId.isEmpty {
                            seenMessages.insert(msgKey)
                        }

                        guard !isDuplicate else { continue }

                        // ---- 365-day dayStats ----
                        var cost = 0.0
                        if !model.isEmpty && totalTokens > 0 {
                            cost = CostCalculator.cost(
                                modelId: model,
                                input: inputTokens,
                                output: outputTokens,
                                cacheRead: cacheRead,
                                cacheCreation: cacheWrite,
                                oneHourCacheCreation: oneHourCacheWrite
                            )
                        }
                        dayTokenMap[day, default: 0] += totalTokens
                        dayCostMap[day,  default: 0.0] += cost

                        // ---- 30-day activity & token data (deduplicated) ----
                        guard day >= cutoff30 else { continue }

                        // Session count per day
                        if !sessionId.isEmpty {
                            daySessionIds[day, default: []].insert(sessionId)
                        }

                        // Message count
                        dayMessageCounts[day, default: 0] += 1

                        // Tool-use count from message.content
                        if let contentArray = messageObj?["content"] as? [[String: Any]] {
                            let toolCount = contentArray.filter { ($0["type"] as? String) == "tool_use" }.count
                            dayToolCounts[day, default: 0] += toolCount
                        }

                        // Model tokens (input + output only, matching DailyModelTokens convention)
                        if !model.isEmpty {
                            let io = inputTokens + outputTokens
                            dayModelTokenMap[day, default: [:]][model, default: 0] += io
                            model30dBreakdown[model, default: ModelTokenBreakdown()].input += inputTokens
                            model30dBreakdown[model, default: ModelTokenBreakdown()].output += outputTokens
                            model30dBreakdown[model, default: ModelTokenBreakdown()].cacheRead += cacheRead
                            model30dBreakdown[model, default: ModelTokenBreakdown()].cacheCreation += cacheWrite
                            model30dBreakdown[model, default: ModelTokenBreakdown()].oneHourCacheCreation += oneHourCacheWrite
                        }
                    }
        }

        // Build dayStats
        var resultDayStats: [Date: DayStats] = [:]
        for (day, tokens) in dayTokenMap {
            resultDayStats[day] = DayStats(tokens: tokens, cost: dayCostMap[day] ?? 0.0)
        }

        // Build last-30-days activity (sorted ascending)
        var activity: [DailyActivity] = []
        var cursor = cutoff30
        while cursor <= today {
            let dateStr = DateFormatter.isoDate.string(from: cursor)
            let msgCount  = dayMessageCounts[cursor] ?? 0
            let sessCount = daySessionIds[cursor]?.count ?? 0
            let toolCount = dayToolCounts[cursor] ?? 0
            activity.append(DailyActivity(
                date: dateStr,
                messageCount: msgCount,
                sessionCount: sessCount,
                toolCallCount: toolCount
            ))
            cursor = calendar.date(byAdding: .day, value: 1, to: cursor) ?? cursor.addingTimeInterval(86_400)
        }

        // Build last-30-days token data (sorted ascending)
        var tokens: [DailyModelTokens] = []
        cursor = cutoff30
        while cursor <= today {
            let dateStr = DateFormatter.isoDate.string(from: cursor)
            let byModel = dayModelTokenMap[cursor] ?? [:]
            tokens.append(DailyModelTokens(date: dateStr, tokensByModel: byModel))
            cursor = calendar.date(byAdding: .day, value: 1, to: cursor) ?? cursor.addingTimeInterval(86_400)
        }

        return (
            dayStats: resultDayStats,
            activity: activity,
            tokens: tokens,
            modelBreakdown: model30dBreakdown,
            models: models
        )
    }
}
