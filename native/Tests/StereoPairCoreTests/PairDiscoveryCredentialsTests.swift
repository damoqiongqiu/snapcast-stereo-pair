import Foundation
import XCTest
@testable import StereoPairCore

final class PairDiscoveryCredentialsTests: XCTestCase {
    func testLoadsCredentialFiles() throws {
        let root = try temporaryDirectory(mode: 0o700)
        let metadata = root.appendingPathComponent("pair-discovery.json")
        let secret = root.appendingPathComponent("pair-discovery-secret")
        try Data(#"{"schemaVersion":1,"pairId":"00112233445566778899aabbccddeeff"}"#.utf8)
            .write(to: metadata)
        try Data(repeating: 5, count: 32).write(to: secret)
        for file in [metadata, secret] {
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o600],
                ofItemAtPath: file.path
            )
        }

        let credentials = try PairDiscoveryCredentials.load(from: root)
        XCTAssertEqual(credentials.pairID, Data(hex: "00112233445566778899aabbccddeeff"))
        XCTAssertEqual(credentials.secret, Data(repeating: 5, count: 32))
    }

    func testLoadsUppercasePairID() throws {
        let root = try credentialDirectory(
            metadata: #"{"schemaVersion":1,"pairId":"00112233445566778899AABBCCDDEEFF"}"#
        )

        let credentials = try PairDiscoveryCredentials.load(from: root)
        XCTAssertEqual(credentials.pairID, Data(hex: "00112233445566778899aabbccddeeff"))
    }

    func testRejectsWrongSecretLength() {
        XCTAssertThrowsError(try PairDiscoveryCredentials(
            pairID: Data(repeating: 1, count: 16),
            secret: Data(repeating: 2, count: 31)
        ))
    }

    func testRejectsInvalidMetadataSchemas() throws {
        let invalidMetadata = [
            #"{"schemaVersion":2,"pairId":"00112233445566778899aabbccddeeff"}"#,
            #"{"schemaVersion":1,"pairId":"00112233445566778899aabbccddee"}"#,
            #"{"schemaVersion":1,"pairId":"00112233445566778899aabbccddeefg"}"#,
            #"{"pairId":"00112233445566778899aabbccddeeff"}"#
        ]

        for metadata in invalidMetadata {
            let root = try credentialDirectory(metadata: metadata)
            XCTAssertThrowsError(try PairDiscoveryCredentials.load(from: root))
        }
    }

    func testRejectsReadableCredentialFiles() throws {
        let root = try temporaryDirectory(mode: 0o700)
        try Data(#"{"schemaVersion":1,"pairId":"00112233445566778899aabbccddeeff"}"#.utf8)
            .write(to: root.appendingPathComponent("pair-discovery.json"))
        let secretURL = root.appendingPathComponent("pair-discovery-secret")
        try Data(repeating: 5, count: 32).write(to: secretURL)
        for file in [root.appendingPathComponent("pair-discovery.json"), secretURL] {
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o600],
                ofItemAtPath: file.path
            )
        }
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o644],
            ofItemAtPath: secretURL.path
        )

        XCTAssertThrowsError(try PairDiscoveryCredentials.load(from: root))
    }

    func testRejectsReadableStateDirectory() throws {
        let root = try temporaryDirectory(mode: 0o755)
        let metadata = root.appendingPathComponent("pair-discovery.json")
        let secret = root.appendingPathComponent("pair-discovery-secret")
        try Data(#"{"schemaVersion":1,"pairId":"00112233445566778899aabbccddeeff"}"#.utf8)
            .write(to: metadata)
        try Data(repeating: 5, count: 32).write(to: secret)
        for file in [metadata, secret] {
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o600],
                ofItemAtPath: file.path
            )
        }

        XCTAssertThrowsError(try PairDiscoveryCredentials.load(from: root))
    }

    private func credentialDirectory(metadata: String) throws -> URL {
        let root = try temporaryDirectory(mode: 0o700)
        let metadataURL = root.appendingPathComponent("pair-discovery.json")
        let secretURL = root.appendingPathComponent("pair-discovery-secret")
        try Data(metadata.utf8).write(to: metadataURL)
        try Data(repeating: 5, count: 32).write(to: secretURL)
        for file in [metadataURL, secretURL] {
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o600],
                ofItemAtPath: file.path
            )
        }
        return root
    }

    private func temporaryDirectory(mode: Int) throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("pair-discovery-credentials-\(UUID().uuidString)")
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: false,
            attributes: [.posixPermissions: mode]
        )
        addTeardownBlock {
            try? FileManager.default.removeItem(at: directory)
        }
        return directory
    }
}

private extension Data {
    init(hex: String) {
        self.init(stride(from: 0, to: hex.count, by: 2).map { index in
            let start = hex.index(hex.startIndex, offsetBy: index)
            let end = hex.index(start, offsetBy: 2)
            return UInt8(hex[start..<end], radix: 16)!
        })
    }
}
