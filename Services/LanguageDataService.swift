// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
import GRDB

/// Coordinates fetching language data packs from Scribe-Server and persisting them to App Group storage.
final class LanguageDataService {
    static let shared = LanguageDataService()

    private static let appGroupIdentifier = "group.be.scri.userDefaultsContainer"

    private let apiClient: LanguageDataAPIClient
    private let userDefaults: UserDefaults
    private let legacyUserDefaults: UserDefaults?
    private let containerURLProvider: () -> URL?
    private let lastUpdateKey = "last_update_"

    init(
        apiClient: LanguageDataAPIClient = .shared,
        userDefaults: UserDefaults? = UserDefaults(suiteName: LanguageDataService.appGroupIdentifier),
        legacyUserDefaults: UserDefaults? = .standard,
        containerURLProvider: @escaping () -> URL? = {
            FileManager.default.containerURL(
                forSecurityApplicationGroupIdentifier: LanguageDataService.appGroupIdentifier
            )
        }
    ) {
        self.apiClient = apiClient
        self.userDefaults = userDefaults ?? .standard
        // Avoid redundant legacy lookups if App Group defaults are unavailable.
        self.legacyUserDefaults = (self.userDefaults === legacyUserDefaults)
            ? nil : legacyUserDefaults
        self.containerURLProvider = containerURLProvider
    }

    // MARK: Download Data

    /// Downloads language data from the API and syncs the local SQLite database if newer or missing.
    func downloadData(language: String, forceDownload: Bool = false) async throws {
        let localLastUpdate = getLastUpdate(for: language) ?? "1970-01-01"
        let needsDatabase = !hasData(for: language)

        // Fetch data from API.
        let response = try await apiClient.fetchLanguageData(language: language)
        let serverLastUpdate = response.contract.updatedAt

        // Check if update is needed.
        if forceDownload || needsDatabase
            || isUpdateAvailable(local: localLastUpdate, server: serverLastUpdate) {
            try syncDatabaseForLanguage(language: language, response: response)
            saveLastUpdate(serverLastUpdate, for: language)
        }
    }

    // MARK: Check for Updates

    /// Returns whether Scribe-Server has newer data than the locally stored timestamp.
    func checkForUpdates(language: String) async throws -> Bool {
        let localLastUpdate = getLastUpdate(for: language) ?? "1970-01-01"
        let versionResponse = try await apiClient.fetchDataVersion(language: language)

        return versionResponse.versions.values.contains { serverDate in
            isUpdateAvailable(local: localLastUpdate, server: serverDate)
        }
    }

    // MARK: Has Data

    /// Returns true only when both a saved update timestamp and the SQLite file exist.
    func hasData(for language: String) -> Bool {
        guard getLastUpdate(for: language) != nil,
              let dbURL = databaseURL(for: language)
        else {
            return false
        }
        return FileManager.default.fileExists(atPath: dbURL.path)
    }

    // MARK: Sync Database

    /// Writes the downloaded language data to a temporary SQLite file and replaces the live database atomically.
    private func syncDatabaseForLanguage(
        language: String,
        response: DataResponse
    ) throws {
        guard let containerURL = containerURLProvider()
        else {
            throw NSError(
                domain: "AppGroup", code: -1,
                userInfo: [NSLocalizedDescriptionKey: "App group container not found"]
            )
        }

        let dbURL = containerURL.appendingPathComponent(
            "\(language.uppercased())LanguageData.sqlite"
        )
        let tempURL = containerURL.appendingPathComponent(
            "\(language.uppercased())LanguageData-\(UUID().uuidString).sqlite.tmp"
        )

        let fileManager = FileManager.default
        defer {
            try? fileManager.removeItem(at: tempURL)
        }

        do {
            let dbQueue = try DatabaseQueue(path: tempURL.path)
            try dbQueue.write { db in
                // Create tables from the latest contract schema.
                for (tableName, columns) in response.contract.fields {
                    let columnDefs = columns.map { columnName, _ in
                        columnName == "lexemeID"
                            ? "lexemeID TEXT PRIMARY KEY"
                            : "\"\(columnName)\" TEXT"
                    }.joined(separator: ", ")

                    try db.execute(
                        sql: """
                            CREATE TABLE "\(tableName)" (
                                \(columnDefs)
                            )
                        """
                    )
                }

                // Insert data.
                for (tableName, rows) in response.data {
                    for row in rows {
                        let nonNilRow = row.compactMapValues { $0 }
                        guard !nonNilRow.isEmpty else { continue }

                        let columns = nonNilRow.keys.map { "\"\($0)\"" }.joined(separator: ", ")
                        let placeholders = Array(repeating: "?", count: nonNilRow.count).joined(
                            separator: ", "
                        )
                        let values = Array(nonNilRow.values)

                        try db.execute(
                            sql: """
                            INSERT OR REPLACE INTO "\(tableName)" (\(columns))
                            VALUES (\(placeholders))
                            """,
                            arguments: StatementArguments(values)
                        )
                    }
                }
            }
            try dbQueue.close()
        }

        if fileManager.fileExists(atPath: dbURL.path) {
            _ = try fileManager.replaceItemAt(dbURL, withItemAt: tempURL)
        } else {
            try fileManager.moveItem(at: tempURL, to: dbURL)
        }
    }

    // MARK: Private Helpers

    private func databaseURL(for language: String) -> URL? {
        containerURLProvider()?.appendingPathComponent(
            "\(language.uppercased())LanguageData.sqlite"
        )
    }

    private func isUpdateAvailable(local: String, server: String) -> Bool {
        let localDate = String(local.prefix(10))
        let serverDate = String(server.prefix(10))
        return serverDate > localDate
    }

    private func getLastUpdate(for language: String) -> String? {
        let key = "\(lastUpdateKey)\(language)"
        if let date = userDefaults.string(forKey: key) {
            return date
        }
        // Migrate any existing timestamp from UserDefaults.standard into the App Group store.
        if let legacyDate = legacyUserDefaults?.string(forKey: key) {
            userDefaults.set(legacyDate, forKey: key)
            legacyUserDefaults?.removeObject(forKey: key)
            return legacyDate
        }
        return nil
    }

    private func saveLastUpdate(_ date: String, for language: String) {
        userDefaults.set(date, forKey: "\(lastUpdateKey)\(language)")
    }
}
