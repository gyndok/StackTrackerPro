import Foundation
import SwiftData
import os

struct CSVExportResult {
    let csvString: String
    let totalRows: Int
    let cashCount: Int
    let tournamentCount: Int
}

struct CSVExporter {

    private static let logger = Logger(subsystem: "com.gyndok.stacktrackerpro", category: "CSVExporter")

    /// Column order for a history export. One row per tournament or cash
    /// session, active and completed alike. Header names are the contract
    /// the importer's aliases and the export tests both check.
    static let columns: [String] = [
        "Date",
        "Status",
        "Format",
        "Game Type",
        "Venue",
        "Event Name",
        "Stakes",
        "Buy-in",
        "Rebuys",
        "Add-ons",
        "Add-on Cost",
        "Total Investment",
        "Field Size",
        "Finish Place",
        "Payout",
        "Profit",
        "Bounties",
        "Bounty Amount",
        "Bounty Winnings",
        "Duration (hours)",
        "Notes",
    ]

    /// Exports every tournament and cash session. Status is not a filter:
    /// a live tournament (and any paused or setup record) is a real row.
    /// Fetching only `statusRaw == "completed"` dropped the in-progress
    /// event and, when nothing was finished yet, produced no data rows.
    ///
    /// Buy-in is the price of one entry. Total Investment is buy-in ×
    /// (1 + rebuys) plus player add-ons. Notes are the session's hand notes.
    /// Cash rows also include `CashSession.notes` when that string is not
    /// already one of the hand notes.
    ///
    /// Fetch failures are logged and that record type is omitted. The
    /// method stays non-throwing because Settings owns the call site.
    static func exportCSV(from context: ModelContext) -> CSVExportResult {
        var rows: [(date: Date, line: String)] = []
        var cashCount = 0
        var tournamentCount = 0

        let dateFormatter = DateFormatter()
        dateFormatter.dateFormat = "MM/dd/yyyy"
        dateFormatter.locale = Locale(identifier: "en_US_POSIX")

        do {
            let cashSessions = try context.fetch(
                FetchDescriptor<CashSession>(sortBy: [SortDescriptor(\.startTime)])
            )
            for session in cashSessions {
                rows.append((
                    date: session.date,
                    line: csvLine(cashFields(session, dateFormatter: dateFormatter))
                ))
                cashCount += 1
            }
        } catch {
            logger.error("CSV export: failed to fetch cash sessions: \(error.localizedDescription, privacy: .public)")
        }

        do {
            let tournaments = try context.fetch(
                FetchDescriptor<Tournament>(sortBy: [SortDescriptor(\.startDate)])
            )
            for tournament in tournaments {
                rows.append((
                    date: tournament.startDate,
                    line: csvLine(tournamentFields(tournament, dateFormatter: dateFormatter))
                ))
                tournamentCount += 1
            }
        } catch {
            logger.error("CSV export: failed to fetch tournaments: \(error.localizedDescription, privacy: .public)")
        }

        rows.sort { $0.date < $1.date }

        let csvLines = [csvLine(columns)] + rows.map(\.line)
        return CSVExportResult(
            csvString: csvLines.joined(separator: "\n"),
            totalRows: rows.count,
            cashCount: cashCount,
            tournamentCount: tournamentCount
        )
    }

    // MARK: - Rows

    private static func tournamentFields(_ tournament: Tournament, dateFormatter: DateFormatter) -> [String] {
        let hours = tournamentDurationHours(tournament).map(formatHours) ?? ""
        return [
            dateFormatter.string(from: tournament.startDate),
            tournament.status.label,
            "Tournament",
            tournament.gameTypeRaw,
            tournament.venueName ?? "",
            tournament.name,
            "",
            String(tournament.buyIn),
            String(tournament.rebuysUsed),
            String(tournament.playerAddOnsUsed),
            String(tournament.addOnCost),
            String(tournament.totalInvestment),
            tournament.fieldSize > 0 ? String(tournament.fieldSize) : "",
            tournament.finishPosition.map(String.init) ?? "",
            tournament.payout.map(String.init) ?? "",
            tournament.profit.map(String.init) ?? "",
            String(tournament.bountiesCollected),
            String(tournament.bountyAmount),
            String(tournament.bountyWinnings),
            hours,
            tournamentNotes(tournament),
        ]
    }

    private static func cashFields(_ session: CashSession, dateFormatter: DateFormatter) -> [String] {
        let hours = cashDurationHours(session).map(formatHours) ?? ""
        return [
            dateFormatter.string(from: session.date),
            session.status.label,
            "Cash",
            session.gameTypeRaw,
            session.venueName ?? "",
            "",
            session.stakes,
            String(session.buyInTotal),
            "",
            "",
            "",
            String(session.buyInTotal),
            "",
            "",
            session.cashOut.map(String.init) ?? "",
            session.profit.map(String.init) ?? "",
            "",
            "",
            "",
            hours,
            cashNotes(session),
        ]
    }

    /// Notes taken at the table are `HandNote` rows. Cash sessions also keep
    /// a single `notes` string from older imports; include it when it is not
    /// already one of those rows.
    private static func tournamentNotes(_ tournament: Tournament) -> String {
        noteLines(tournament.sortedHandNotes, extra: nil)
    }

    private static func cashNotes(_ session: CashSession) -> String {
        noteLines(session.sortedHandNotes, extra: session.notes)
    }

    private static func noteLines(_ notes: [HandNote], extra: String?) -> String {
        var parts = notes
            .map(\.descriptionText)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        if let extra = extra?.trimmingCharacters(in: .whitespacesAndNewlines),
           !extra.isEmpty,
           !parts.contains(extra) {
            parts.append(extra)
        }
        return parts.joined(separator: "\n")
    }

    /// Completed sessions use the stored duration (pauses already removed).
    /// Live sessions report time played so far. A setup that never started
    /// has no duration.
    private static func tournamentDurationHours(_ tournament: Tournament) -> Double? {
        if tournament.status == .setup && tournament.endDate == nil {
            return nil
        }
        return tournament.elapsedHours
    }

    private static func cashDurationHours(_ session: CashSession) -> Double? {
        if let duration = session.duration {
            return duration / 3600
        }
        guard session.status == .active || session.status == .paused else { return nil }
        return max(0, Date().timeIntervalSince(session.startTime) / 3600)
    }

    /// Locale-stable decimal. `String(format:)` without a locale writes
    /// "8,00" on devices that use a comma decimal mark and splits the column.
    private static func formatHours(_ hours: Double) -> String {
        String(format: "%.2f", locale: Locale(identifier: "en_US_POSIX"), hours)
    }

    // MARK: - CSV

    private static func csvLine(_ fields: [String]) -> String {
        fields.map(escapeCSV).joined(separator: ",")
    }

    /// RFC 4180: quote a field that contains a comma, quote, or line break,
    /// and escape embedded quotes by doubling them.
    private static func escapeCSV(_ value: String) -> String {
        if value.contains(",") || value.contains("\"") || value.contains("\n") || value.contains("\r") {
            let escaped = value.replacingOccurrences(of: "\"", with: "\"\"")
            return "\"\(escaped)\""
        }
        return value
    }
}
