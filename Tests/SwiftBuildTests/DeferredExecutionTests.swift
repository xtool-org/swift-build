//===----------------------------------------------------------------------===//
//
// This source file is part of the Swift open source project
//
// Copyright (c) 2025 Apple Inc. and the Swift project authors
// Licensed under Apache License v2.0 with Runtime Library Exception
//
// See http://swift.org/LICENSE.txt for license information
// See http://swift.org/CONTRIBUTORS.txt for the list of Swift project authors
//
//===----------------------------------------------------------------------===//

import Foundation
import SWBTestSupport
import SwiftBuild
import SwiftBuildTestSupport
import SWBUtil
import Testing
import SWBCore
import Synchronization

@Suite(.requireHostOS(.macOS))
fileprivate struct DeferredExecutionTests: CoreBasedTests {
    @Test(.requireSDKs(.macOS), .requireXcode16(), arguments: [true, false])
    func testDeferredExecution(isOn: Bool) async throws {
        try await withTemporaryDirectory { tmpDir in
            let fs: any FSProxy = localFS

            let testProject = TestProject(
                "aProject",
                sourceRoot: tmpDir,
                groupTree: TestGroup(
                    "Sources", children: [
                        TestFile("assets.xcassets"),
                        TestFile("foo.c"),
                        TestFile("foo.swift"),
                    ]),
                buildConfigurations: [
                    TestBuildConfiguration("Debug", buildSettings: [
                        "ASSETCATALOG_COMPILER_GENERATE_ASSET_SYMBOLS": "NO",
                        "ALWAYS_SEARCH_USER_PATHS": "NO",
                        "GENERATE_INFOPLIST_FILE": "YES",
                        "PRODUCT_NAME": "$(TARGET_NAME)",
                        "ONLY_ACTIVE_ARCH": "YES",
                        "SDKROOT": "macosx",
                        "SWIFT_VERSION": "5.0",
                        // Disable explicit modules here so the swift-frontend invocations we see don't depend on the structure of the SDK
                        "SWIFT_ENABLE_EXPLICIT_MODULES": "NO",
                        "_EXPERIMENTAL_SWIFT_EXPLICIT_MODULES": "NO",

                        // TAPI can't read the "world's smallest dylib", so don't run that
                        "GENERATE_INTERMEDIATE_TEXT_BASED_STUBS": "NO",
                        // Since we don't get the linker's SDK imports output here, skip it.
                        "ENABLE_SDK_IMPORTS": "NO",
                    ])
                ],
                targets: [
                    TestStandardTarget(
                        "Foo",
                        type: .framework,
                        buildConfigurations: [
                            TestBuildConfiguration("Debug", buildSettings: [:])
                        ],
                        buildPhases: [
                            TestSourcesBuildPhase([
                                "assets.xcassets",
                                "foo.c",
                                "foo.swift",
                            ])
                        ]),
                ])

            let SRCROOT = tmpDir.str

            try await fs.writeAssetCatalog(Path(SRCROOT).join("assets.xcassets"))
            try fs.write(Path(SRCROOT).join("foo.c"), contents: "")
            try fs.write(Path(SRCROOT).join("foo.swift"), contents: "")

            let testWorkspace = TestWorkspace("aWorkspace", sourceRoot: tmpDir, projects: [testProject])

            let delegate = MockBuildOperationDelegate()
            try await withTester(testWorkspace, fs: fs, userPreferences: UserPreferences.defaultForTesting.with(allowsExternalToolExecution: isOn)) { tester in
                try await tester.checkBuild(SWBBuildParameters(configuration: "Debug", activeRunDestination: .macOS, overrides: ["AD_HOC_CODE_SIGNING_ALLOWED": "YES", "CODE_SIGNING_ALLOWED": "YES", "CODE_SIGN_IDENTITY": "-"]), delegate: delegate) { results in
                    results.checkNoFailedTasks()
                    results.checkNoDiagnostics()
                }
            }

            // Only check that the tools we care about were (or weren't) offered to the client. Other tools may also be
            // offered (and are executed normally), and the exact number of invocations of each tool is an implementation
            // detail of the build, so neither is checked here.
            let requestedTools = delegate.requestedTools
            if isOn {
                for tool in DeferredTool.allCases {
                    #expect(requestedTools.contains(tool), "Expected deferred execution to be requested for \(tool)")
                }
            } else {
                #expect(requestedTools.isEmpty, "Expected no deferred execution requests when external tool execution is disabled, got \(requestedTools)")
            }

            // Check for evidence that actool actually ran (it doesn't always create a .car file)
            #expect(fs.exists(Path(SRCROOT).join("build/aProject.build/Debug/Foo.build/assetcatalog_generated_info.plist")))

            let binaryContents = try fs.read(Path(SRCROOT).join("build/Debug/Foo.framework/Versions/A/Foo"))
            if isOn {
                // Assert that the execution actually was deferred
                #expect(binaryContents == ByteString(smallestMachoBytes))
            } else {
                // Assert that the execution was not deferred and there is a real Mach-O
                #expect(binaryContents != ByteString(smallestMachoBytes))
                #expect(binaryContents.bytes[0..<4] == [0xcf, 0xfa, 0xed, 0xfe])
            }
        }
    }
}

/// The build tools whose deferred execution this test checks for.
fileprivate enum DeferredTool: CaseIterable, Hashable, CustomStringConvertible {
    case assetCatalog
    case codeSign
    case clang
    case swift
    case linker
    case derq

    /// Classifies a command line, returning `nil` for tools this test doesn't care about (including version/info queries made during planning).
    init?(commandLine: [String]) {
        let arguments = commandLine.dropFirst()
        switch commandLine.first.map(Path.init)?.basename {
        case "actool" where !arguments.contains("--version"):
            self = .assetCatalog
        case "codesign":
            self = .codeSign
        case "clang" where arguments.first == "-v":
            // Tool info discovery.
            return nil
        case "clang" where arguments.contains("-c"):
            self = .clang
        case "clang" where arguments.contains(where: { $0.hasSuffix("_dependency_info.dat") }):
            self = .linker
        case "swift-frontend":
            self = .swift
        case "derq":
            self = .derq
        default:
            return nil
        }
    }

    var description: String {
        switch self {
        case .assetCatalog: "actool"
        case .codeSign: "codesign"
        case .clang: "clang"
        case .swift: "swift-frontend"
        case .linker: "linker"
        case .derq: "derq"
        }
    }
}

fileprivate final class MockBuildOperationDelegate: SWBPlanningOperationDelegate, Sendable {
    private let _requestedTools = SWBMutex<Set<DeferredTool>>([])

    var requestedTools: Set<DeferredTool> {
        _requestedTools.withLock { $0 }
    }

    func provisioningTaskInputs(targetGUID: String, provisioningSourceData: SWBProvisioningTaskInputsSourceData) async -> SWBProvisioningTaskInputs {
        let signedEntitlements = provisioningSourceData.entitlementsDestination == "Signature"
        ? provisioningSourceData.productTypeEntitlements.merging(["application-identifier": .plString(provisioningSourceData.bundleIdentifier)], uniquingKeysWith: { _, new in new }).merging(provisioningSourceData.projectEntitlements ?? [:], uniquingKeysWith: { _, new in new })
        : [:]

        let simulatedEntitlements = provisioningSourceData.entitlementsDestination == "__entitlements"
        ? provisioningSourceData.productTypeEntitlements.merging(["application-identifier": .plString(provisioningSourceData.bundleIdentifier)], uniquingKeysWith: { _, new in new }).merging(provisioningSourceData.projectEntitlements ?? [:], uniquingKeysWith: { _, new in new })
        : [:]

        return SWBProvisioningTaskInputs(identityHash: "-", identityName: "-", profileName: nil, profileUUID: nil, profilePath: nil, designatedRequirements: nil, signedEntitlements: signedEntitlements.merging(provisioningSourceData.sdkRoot.contains("simulator") ? ["get-task-allow": .plBool(true)] : [:], uniquingKeysWith: { _, new  in new }), simulatedEntitlements: simulatedEntitlements, appIdentifierPrefix: nil, teamIdentifierPrefix: nil, isEnterpriseTeam: false, keychainPath: nil, errors: [], warnings: [])
    }

    func executeExternalTool(commandLine: [String], workingDirectory: String?, environment: [String: String]) async throws -> SWBExternalToolResult {
        guard let tool = DeferredTool(commandLine: commandLine) else {
            // Anything else just runs normally.
            return .deferred
        }
        _requestedTools.withLock { _ = $0.insert(tool) }

        switch tool {
        case .codeSign, .derq:
            return .result(status: .exit(0), stdout: Data(), stderr: Data())
        case .linker:
            // Produce a fake binary so we can tell that the link was handled by the client.
            let outputBinary = try #require(commandLine.firstIndex(of: "-o").map { Path(commandLine[$0 + 1]) })
            try localFS.write(outputBinary, contents: ByteString(smallestMachoBytes))

            let dependencyInfo = try #require(commandLine.first(where: { $0.hasSuffix("_dependency_info.dat") }).map(Path.init))
            try localFS.write(dependencyInfo, contents: ByteString(DependencyInfo(version: "1").asBytes()))

            return .result(status: .exit(0), stdout: Data(), stderr: Data())
        case .assetCatalog, .clang, .swift:
            return .deferred
        }
    }
}

fileprivate let smallestMachoBytes: [UInt8] = [
    0xcf, 0xfa, 0xed, 0xfe, // magic
    0x00, 0x00, 0x00, 0x00, // cputype
    0x00, 0x00, 0x00, 0x00, // cpusubtype
    0x06, 0x00, 0x00, 0x00, // filetype
    0x00, 0x00, 0x00, 0x00, // ncmds
    0x00, 0x00, 0x00, 0x00, // sizeofcmds
    0x00, 0x00, 0x00, 0x00, // flags
]
