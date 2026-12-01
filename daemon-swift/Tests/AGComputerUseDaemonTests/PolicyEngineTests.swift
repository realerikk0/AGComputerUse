import Foundation
import Testing
@testable import AGComputerUseCore

@Suite("PolicyEngine Security Floor & Precedence Tests")
struct PolicyEngineTests {
    @Test("Hardcoded system deny floor cannot be overridden even by wildcard allow policy")
    func systemDenyFloorCannotBeOverridden() async throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("agcu_policy_test_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let policyURL = tmpDir.appendingPathComponent("policy.json")
        let permissiveDoc = PolicyDocument(
            version: 1,
            defaultTier: .allow,
            requireAskForForeground: false,
            rules: .init(deny: [], view_only: [], ask: [], allow: ["*"])
        )
        try JSONEncoder().encode(permissiveDoc).write(to: policyURL)

        let engine = PolicyEngine(policyFileURL: policyURL)
        #expect(await engine.classify(bundleId: "com.agcomputeruse.daemon") == .deny)
        #expect(await engine.classify(bundleId: "com.apple.SecurityAgent") == .deny)
        #expect(await engine.classify(bundleId: "com.apple.CoreAuthUI") == .deny)
        #expect(await engine.classify(bundleId: "com.apple.LocalAuthentication.UIAgent") == .deny)
        #expect(await engine.classify(bundleId: "com.apple.loginwindow") == .deny)
        #expect(await engine.classify(bundleId: "com.apple.SystemSettings") == .deny)
        #expect(await engine.classify(bundleId: "com.apple.keychainaccess") == .deny)
        #expect(await engine.classify(bundleId: "", ownerName: "CoreAuthUI") == .deny)
        #expect(await engine.classify(bundleId: "", ownerName: "SomeUnknownHelper") == .ask)
        #expect(await engine.classify(bundleId: "com.apple.Notes") == .allow)
    }

    @Test("Default policy classifies Antigravity & 1Password as deny, Safari as view_only, Terminal as ask, Calculator as allow")
    func defaultPolicyTiers() async {
        let missingURL = URL(fileURLWithPath: "/tmp/nonexistent_agcu_policy_\(UUID().uuidString).json")
        let engine = PolicyEngine(policyFileURL: missingURL)

        #expect(await engine.classify(bundleId: "com.google.antigravity") == .deny)
        #expect(await engine.classify(bundleId: "com.google.antigravity.canary") == .deny)
        #expect(await engine.classify(bundleId: "com.1password.1password") == .deny)
        #expect(await engine.classify(bundleId: "com.apple.Safari") == .viewOnly)
        #expect(await engine.classify(bundleId: "com.apple.Terminal") == .ask)
        #expect(await engine.classify(bundleId: "com.unknown.thirdpartyapp") == .ask)
        #expect(await engine.classify(bundleId: "com.apple.calculator") == .allow)
        #expect(await engine.classify(bundleId: "com.apple.Notes") == .allow)
    }

    @Test("Partial JSON policy file uses safe defaults while invalid default_tier fails closed")
    func partialPolicyAndInvalidTier() async throws {
        let partialURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("partial_policy_\(UUID().uuidString).json")
        try Data(#"{"rules":{"allow":["com.example.demo"]}}"#.utf8).write(to: partialURL)
        defer { try? FileManager.default.removeItem(at: partialURL) }

        let partialEngine = PolicyEngine(policyFileURL: partialURL)
        #expect(await partialEngine.classify(bundleId: "com.example.demo") == .allow)
        #expect(await partialEngine.classify(bundleId: "com.example.other") == .ask)
        #expect(await partialEngine.requiresAskForForeground() == true)

        let invalidTierURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("invalid_tier_policy_\(UUID().uuidString).json")
        try Data(#"{"version":1,"default_tier":"alow","rules":{"allow":["com.apple.calculator"]}}"#.utf8).write(to: invalidTierURL)
        defer { try? FileManager.default.removeItem(at: invalidTierURL) }

        let invalidEngine = PolicyEngine(policyFileURL: invalidTierURL)
        #expect(await invalidEngine.classify(bundleId: "com.apple.calculator") == .deny)
    }

    @Test("Corrupted JSON policy file fails closed to deny")
    func corruptedPolicyFailsClosed() async throws {
        let tmpURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("corrupt_policy_\(UUID().uuidString).json")
        try Data("{ invalid json".utf8).write(to: tmpURL)
        defer { try? FileManager.default.removeItem(at: tmpURL) }

        let engine = PolicyEngine(policyFileURL: tmpURL)
        #expect(await engine.classify(bundleId: "com.apple.calculator") == .deny)
    }
}
