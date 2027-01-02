// SPDX-License-Identifier: GPL-3.0-or-later

/*
 * Tests for LanguageDataService App Group storage, atomic SQLite sync, and update checks.
 */

import Foundation
import GRDB
import XCTest

@testable import Scribe

private final class MockURLProtocol: URLProtocol {
    static var requestHandler: ((URLRequest) throws -> (HTTPURLResponse, Data))?

    override static func canInit(with _: URLRequest) -> Bool {
        true
    }

    override static func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        guard let handler = MockURLProtocol.requestHandler
        else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }

        do {
            let (response, data) = try handler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

final class LanguageDataServiceTest: XCTestCase {
    private var tempDirectory: URL!
    private var appGroupSuiteName: String!
    private var legacySuiteName: String!
    private var appGroupDefaults: UserDefaults!
    private var legacyDefaults: UserDefaults!
    private var apiClient: LanguageDataAPIClient!
    private var sut: LanguageDataService!

    override func setUpWithError() throws {
        try super.setUpWithError()

        tempDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("LanguageDataServiceTest-\(UUID().uuidString)")
        try FileManager.default.createDirectory(
            at: tempDirectory, withIntermediateDirectories: true
        )

        appGroupSuiteName = "test.scribe.appgroup.\(UUID().uuidString)"
        legacySuiteName = "test.scribe.legacy.\(UUID().uuidString)"
        appGroupDefaults = try XCTUnwrap(UserDefaults(suiteName: appGroupSuiteName))
        legacyDefaults = try XCTUnwrap(UserDefaults(suiteName: legacySuiteName))

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockURLProtocol.self]
        let session = URLSession(configuration: config)
        apiClient = LanguageDataAPIClient(session: session)

        let directory = try XCTUnwrap(tempDirectory)
        sut = LanguageDataService(
            apiClient: apiClient,
            userDefaults: appGroupDefaults,
            legacyUserDefaults: legacyDefaults,
            containerURLProvider: { directory }
        )
    }

    override func tearDownWithError() throws {
        MockURLProtocol.requestHandler = nil
        appGroupDefaults.removePersistentDomain(forName: appGroupSuiteName)
        legacyDefaults.removePersistentDomain(forName: legacySuiteName)
        if let tempDirectory {
            try? FileManager.default.removeItem(at: tempDirectory)
        }
        sut = nil
        apiClient = nil
        appGroupDefaults = nil
        legacyDefaults = nil
        tempDirectory = nil
        try super.tearDownWithError()
    }

    func testHasDataRequiresBothTimestampAndDatabaseFile() throws {
        appGroupDefaults.set("2026-06-01", forKey: "last_update_de")
        XCTAssertFalse(sut.hasData(for: "de"))

        let dbURL = tempDirectory.appendingPathComponent("DELanguageData.sqlite")
        try Data().write(to: dbURL)
        XCTAssertTrue(sut.hasData(for: "de"))

        appGroupDefaults.removeObject(forKey: "last_update_de")
        XCTAssertFalse(sut.hasData(for: "de"))
    }

    func testMigratesLegacyTimestampToAppGroupDefaults() throws {
        legacyDefaults.set("2026-05-15", forKey: "last_update_de")
        let dbURL = tempDirectory.appendingPathComponent("DELanguageData.sqlite")
        try Data().write(to: dbURL)

        XCTAssertTrue(sut.hasData(for: "de"))
        XCTAssertEqual(appGroupDefaults.string(forKey: "last_update_de"), "2026-05-15")
        XCTAssertNil(legacyDefaults.string(forKey: "last_update_de"))
    }

    func testDownloadDataPersistsSQLiteAndAppGroupTimestamp() async throws {
        let payload = """
        {
            "language": "de",
            "contract": {
                "version": "1.0",
                "updated_at": "2026-06-01",
                "fields": {
                    "nouns": {
                        "lexemeID": "TEXT",
                        "nominativeSingular": "TEXT"
                    }
                }
            },
            "data": {
                "nouns": [
                    {"lexemeID": "L1", "nominativeSingular": "Haus"}
                ]
            }
        }
        """
        stubResponse(statusCode: 200, json: payload)

        try await sut.downloadData(language: "de")

        XCTAssertTrue(sut.hasData(for: "de"))
        XCTAssertEqual(appGroupDefaults.string(forKey: "last_update_de"), "2026-06-01")
        XCTAssertNil(legacyDefaults.string(forKey: "last_update_de"))

        let dbURL = tempDirectory.appendingPathComponent("DELanguageData.sqlite")
        let dbQueue = try DatabaseQueue(path: dbURL.path)
        let word = try await dbQueue.read { db in
            try String.fetchOne(
                db, sql: "SELECT nominativeSingular FROM nouns WHERE lexemeID = 'L1'"
            )
        }
        XCTAssertEqual(word, "Haus")
    }

    func testDownloadDataRedownloadsWhenSQLiteFileIsMissing() async throws {
        appGroupDefaults.set("2026-06-01", forKey: "last_update_de")
        let payload = """
        {
            "language": "de",
            "contract": {
                "version": "1.0",
                "updated_at": "2026-06-01",
                "fields": {
                    "nouns": {
                        "lexemeID": "TEXT",
                        "nominativeSingular": "TEXT"
                    }
                }
            },
            "data": {
                "nouns": [
                    {"lexemeID": "L1", "nominativeSingular": "Buch"}
                ]
            }
        }
        """
        stubResponse(statusCode: 200, json: payload)

        try await sut.downloadData(language: "de")

        XCTAssertTrue(sut.hasData(for: "de"))
    }

    func testSyncReplacesDatabaseAtomicallyWhenSchemaChanges() async throws {
        let v1Payload = """
        {
            "language": "de",
            "contract": {
                "version": "1.0",
                "updated_at": "2026-06-01",
                "fields": {
                    "nouns": {
                        "lexemeID": "TEXT",
                        "nominativeSingular": "TEXT"
                    }
                }
            },
            "data": {
                "nouns": [
                    {"lexemeID": "L1", "nominativeSingular": "Haus"}
                ]
            }
        }
        """
        stubResponse(statusCode: 200, json: v1Payload)
        try await sut.downloadData(language: "de")

        let v2Payload = """
        {
            "language": "de",
            "contract": {
                "version": "2.0",
                "updated_at": "2026-07-01",
                "fields": {
                    "nouns": {
                        "lexemeID": "TEXT",
                        "nominativeSingular": "TEXT",
                        "gender": "TEXT"
                    }
                }
            },
            "data": {
                "nouns": [
                    {"lexemeID": "L2", "nominativeSingular": "Katze", "gender": "F"}
                ]
            }
        }
        """
        stubResponse(statusCode: 200, json: v2Payload)
        try await sut.downloadData(language: "de")

        let dbURL = tempDirectory.appendingPathComponent("DELanguageData.sqlite")
        let dbQueue = try DatabaseQueue(path: dbURL.path)
        let gender = try await dbQueue.read { db in
            try String.fetchOne(db, sql: "SELECT gender FROM nouns WHERE lexemeID = 'L2'")
        }
        XCTAssertEqual(gender, "F")
        XCTAssertEqual(appGroupDefaults.string(forKey: "last_update_de"), "2026-07-01")
    }

    func testCheckForUpdatesComparesServerVersionAgainstAppGroupTimestamp() async throws {
        appGroupDefaults.set("2026-06-01", forKey: "last_update_de")
        stubResponse(
            statusCode: 200,
            json: #"{"language": "de", "versions": {"nouns": "2026-07-01"}}"#
        )
        let hasNewer = try await sut.checkForUpdates(language: "de")
        XCTAssertTrue(hasNewer)

        stubResponse(
            statusCode: 200,
            json: #"{"language": "de", "versions": {"nouns": "2026-06-01"}}"#
        )
        let hasSame = try await sut.checkForUpdates(language: "de")
        XCTAssertFalse(hasSame)
    }

    // MARK: Helpers

    private func stubResponse(statusCode: Int, json: String) {
        MockURLProtocol.requestHandler = { request in
            let url = try XCTUnwrap(request.url)
            let response = try XCTUnwrap(
                HTTPURLResponse(
                    url: url,
                    statusCode: statusCode,
                    httpVersion: nil,
                    headerFields: ["Content-Type": "application/json"]
                )
            )
            return (response, Data(json.utf8))
        }
    }
}
