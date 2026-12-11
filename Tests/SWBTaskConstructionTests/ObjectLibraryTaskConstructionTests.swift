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

import Testing

import SWBCore
import SWBProtocol
import SWBTaskConstruction
import SWBTestSupport
import SWBUtil

@Suite
fileprivate struct ObjectLibraryTaskConstructionTests: CoreBasedTests {
    @Test(.requireSDKs(.host))
    func objectLibraryBasics() async throws {
        let testProject = TestProject(
            "aProject",
            groupTree: TestGroup(
                "SomeFiles",
                children: [
                    TestFile("a.c"),
                    TestFile("b.c"),
                ]),
            buildConfigurations: [
                TestBuildConfiguration(
                    "Debug",
                    buildSettings: [
                        "PRODUCT_NAME": "$(TARGET_NAME)",
                        "SWIFT_EXEC": try await swiftCompilerPath.str,
                        "SWIFT_VERSION": try await swiftVersion,
                    ])
            ],
            targets: [
                TestStandardTarget(
                    "Library",
                    type: .objectLibrary,
                    buildConfigurations: [
                        TestBuildConfiguration("Debug", buildSettings: [:])
                    ],
                    buildPhases: [
                        TestSourcesBuildPhase(["a.c", "b.c"])
                    ]
                )
            ])
        let core = try await getCore()
        let tester = try TaskConstructionTester(core, testProject)

        await tester.checkBuild(BuildParameters(configuration: "Debug", overrides: [:]), runDestination: .host) { results in
            results.checkNoDiagnostics()
            results.checkTask(.matchRuleType("AssembleObjectLibrary")) { task in
                task.checkCommandLineMatches([
                    "builtin-ObjectLibraryAssembler",
                    "--linker-response-file-format",
                    .any,
                    .suffix("a.o"),
                    .suffix("b.o"),
                    "--output",
                    .suffix("Library.objlib"),
                ])
                task.checkInputs([
                    .pathPattern(.suffix("a.o")),
                    .pathPattern(.suffix("b.o")),
                    .namePattern(.any),
                    .namePattern(.any),
                ])
                task.checkOutputs([
                    .pathPattern(.suffix("Library.objlib")),
                    .namePattern(.and(.prefix("Linked Binary "), .suffix("Library.objlib"))),
                ])
            }
        }
    }

    @Test(.requireSDKs(.host), .skipHostOS(.windows, "Windows does not set product permissions"), arguments: [false, true])
    func objectLibraryInstallPostprocessing(skipInstall: Bool) async throws {
        let testProject = TestProject(
            "aProject",
            groupTree: TestGroup("Sources", children: [TestFile("a.c")]),
            buildConfigurations: [
                TestBuildConfiguration("Debug", buildSettings: [
                    "PRODUCT_NAME": "$(TARGET_NAME)",
                    "CODE_SIGNING_ALLOWED": "NO",
                    "INSTALL_PATH": "/usr/local/lib",
                    "INSTALL_OWNER": "exampleUser",
                    "INSTALL_GROUP": "exampleGroup",
                    "INSTALL_MODE_FLAG": "u+w,go-w,a+rX",
                    "SKIP_INSTALL": skipInstall ? "YES" : "NO",
                ]),
            ],
            targets: [
                TestStandardTarget(
                    "Library",
                    type: .objectLibrary,
                    buildPhases: [TestSourcesBuildPhase(["a.c"])]
                ),
            ]
        )
        let tester = try await TaskConstructionTester(getCore(), testProject)

        // The graph integrity checks must establish ordering without using the
        // object library path, since chown and chmod both mutate that path.
        await tester.checkBuild(BuildParameters(action: .install, configuration: "Debug"), runDestination: .host) { results in
            results.checkNoDiagnostics()
            results.checkTask(.matchRuleType("AssembleObjectLibrary")) { task in
                task.checkOutputs([
                    .pathPattern(.suffix("Library.objlib")),
                    .namePattern(.and(.prefix("Linked Binary "), .suffix("Library.objlib"))),
                ])
            }
            results.checkTask(.matchRuleType("SetOwnerAndGroup")) { task in
                results.checkTaskFollows(task, .matchRuleType("AssembleObjectLibrary"))
            }
            results.checkTask(.matchRuleType("SetMode")) { task in
                results.checkTaskFollows(task, .matchRuleType("SetOwnerAndGroup"))
            }
        }
    }

    @Test(
        .requireSDKs(.host),
        arguments: [
            true,
            false,
        ],
    )
    func objectLibraryDoesNotProductStipTaskWhenBinaryStripInstalledProductSetOrUnset(
        isStrippingEnabled: Bool,
    ) async throws {
        let buildConfiguration = "Debug"
        let testProject = TestProject(
            "aProject",
            groupTree: TestGroup(
                "SomeFiles",
                children: [
                    TestFile("a.c"),
                    TestFile("b.c"),
                ],
            ),
            buildConfigurations: [
                TestBuildConfiguration(
                    buildConfiguration,
                    buildSettings: [
                        "PRODUCT_NAME": "$(TARGET_NAME)",
                        "SWIFT_EXEC": try await swiftCompilerPath.str,
                        "SWIFT_VERSION": try await swiftVersion,
                        "DEPLOYMENT_POSTPROCESSING": "YES",
                        "STRIP_INSTALLED_PRODUCT": (isStrippingEnabled ? "YES" : "NO"),
                    ],
                ),
            ],
            targets: [
                TestStandardTarget(
                    "Library",
                    type: .objectLibrary,
                    buildConfigurations: [
                        TestBuildConfiguration(buildConfiguration, buildSettings: [:]),
                    ],
                    buildPhases: [
                        TestSourcesBuildPhase(["a.c", "b.c"]),
                    ],
                ),
            ],
        )
        let core = try await getCore()
        let tester: TaskConstructionTester = try TaskConstructionTester(core, testProject)

        await tester.checkBuild(
            BuildParameters(configuration: buildConfiguration, overrides: [:]),
            runDestination: .host
        ) { results in
            results.checkNoDiagnostics()
            results.checkNoTask(.matchRuleType("Strip"))
        }
    }

    @Test(.requireSDKs(.host))
    func objectLibraryConsumer() async throws {
        let testWorkspace = TestWorkspace(
            "Test",
            projects: [
                TestProject(
                    "aProject",
                    groupTree: TestGroup(
                        "Sources",
                        children: [
                            TestFile("a.swift"),
                            TestFile("b.swift"),
                        ]),
                    buildConfigurations: [
                        TestBuildConfiguration(
                            "Debug",
                            buildSettings: [
                                "CODE_SIGNING_ALLOWED": "NO",
                                "PRODUCT_NAME": "$(TARGET_NAME)",
                                "SWIFT_VERSION": try await swiftVersion,
                                "SWIFT_EXEC": try await swiftCompilerPath.str,
                            ])
                    ],
                    targets: [
                        TestStandardTarget(
                            "Tool",
                            type: .commandLineTool,
                            buildPhases: [
                                TestSourcesBuildPhase([
                                    "b.swift"
                                ]),
                                TestFrameworksBuildPhase([
                                    "Library.objlib"
                                ]),
                            ],
                            dependencies: [
                                "Library"
                            ]
                        ),
                        TestStandardTarget(
                            "Library",
                            type: .objectLibrary,
                            buildPhases: [
                                TestSourcesBuildPhase([
                                    "a.swift"
                                ])
                            ]
                        ),
                    ])
            ])

        let core = try await getCore()
        let tester = try TaskConstructionTester(core, testWorkspace)

        await tester.checkBuild(BuildParameters(configuration: "Debug", overrides: [:]), runDestination: .host) { results in
            results.checkNoDiagnostics()
            results.checkTask(.matchRuleType("Ld")) { task in
                task.checkCommandLineMatches([.and(.suffix("args.resp"), .prefix("@"))])
            }
        }
    }

    @Test(.requireSDKs(.windows))
    func objectLibraryAsOnlyStaticInput() async throws {
        let testWorkspace = TestWorkspace(
            "Test",
            projects: [
                TestPackageProject(
                    "aProject",
                    groupTree: TestGroup(
                        "Sources",
                        children: [
                            TestFile("a.swift")
                        ]),
                    buildConfigurations: [
                        TestBuildConfiguration(
                            "Debug",
                            buildSettings: [
                                "CODE_SIGNING_ALLOWED": "NO",
                                "PRODUCT_NAME": "$(TARGET_NAME)",
                                "SWIFT_VERSION": try await swiftVersion,
                                "SWIFT_EXEC": try await swiftCompilerPath.str,
                            ])
                    ],
                    targets: [
                        TestStandardTarget(
                            "StaticLib",
                            type: .staticLibrary,
                            buildPhases: [
                                // NO sources - only links the object library
                                // This is the key: no source files means no linkerInputNodes,
                                // so line 974's filter determines whether linking happens
                                TestFrameworksBuildPhase([
                                    "Library.objlib"
                                ]),
                                TestSourcesBuildPhase([]),
                            ],
                            dependencies: [
                                "Library"
                            ]
                        ),
                        TestStandardTarget(
                            "Library",
                            type: .objectLibrary,
                            buildPhases: [
                                TestSourcesBuildPhase([
                                    "a.swift"
                                ])
                            ]
                        ),
                    ])
            ])

        let core = try await getCore()
        let tester = try TaskConstructionTester(core, testWorkspace)

        await tester.checkBuild(BuildParameters(configuration: "Debug", overrides: [:]), runDestination: .host) { results in
            results.checkNoDiagnostics()
            // This test verifies that .objectLibrary is included in the
            // staticallyLinkedItemsInFrameworkPhase filter on line 974.
            //
            // Because StaticLib has NO source files:
            // - perArchTasks.isEmpty = true
            // - linkerInputNodes.isEmpty = true
            //
            // Line 999 checks: if (perArchTasks.isEmpty && staticallyLinkedItemsInFrameworkPhase.isEmpty)
            // Line 1005 checks: if (!linkerInputNodes.isEmpty || !staticallyLinkedItemsInFrameworkPhase.isEmpty)
            //
            // If .objectLibrary is NOT in the filter, staticallyLinkedItemsInFrameworkPhase would be empty,
            // causing line 999 to skip linking OR line 1005 to not create the linker task.

            // First check that a Libtool task exists - if .objectLibrary is missing from the filter,
            // no linker task would be created at all for a static lib with no sources
            results.checkTask(.matchRuleType("Libtool")) { task in
                // Verify the object library is being linked
                task.checkCommandLineMatches([.suffix("StaticLib.lib")])
            }
            // Also verify the object library file is in the build
            results.checkTask(.matchRuleType("AssembleObjectLibrary")) { task in
                task.checkCommandLineMatches([.suffix("Library.objlib")])
            }
        }
    }

    /// A static library whose only inputs are object libraries has nothing to put in a file list.
    /// Some archivers (e.g. llvm-libtool-darwin) reject an empty file list, so we shouldn't pass one.
    @Test(.requireSDKs(.macOS))
    func objectLibraryAsOnlyStaticInputOmitsFileList() async throws {
        let testWorkspace = TestWorkspace(
            "Test",
            projects: [
                TestPackageProject(
                    "aProject",
                    groupTree: TestGroup(
                        "Sources",
                        children: [
                            TestFile("a.swift")
                        ]),
                    buildConfigurations: [
                        TestBuildConfiguration(
                            "Debug",
                            buildSettings: [
                                "CODE_SIGNING_ALLOWED": "NO",
                                "PRODUCT_NAME": "$(TARGET_NAME)",
                                "SWIFT_VERSION": try await swiftVersion,
                                "SWIFT_EXEC": try await swiftCompilerPath.str,
                                "LIBTOOL": try await libtoolPath.str,
                            ])
                    ],
                    targets: [
                        TestStandardTarget(
                            "StaticLib",
                            type: .staticLibrary,
                            buildPhases: [
                                TestFrameworksBuildPhase([
                                    "Library.objlib"
                                ]),
                                TestSourcesBuildPhase([]),
                            ],
                            dependencies: [
                                "Library"
                            ]
                        ),
                        TestStandardTarget(
                            "Library",
                            type: .objectLibrary,
                            buildPhases: [
                                TestSourcesBuildPhase([
                                    "a.swift"
                                ])
                            ]
                        ),
                    ])
            ])

        let core = try await getCore()
        let tester = try TaskConstructionTester(core, testWorkspace)

        await tester.checkBuild(BuildParameters(configuration: "Debug", overrides: [:]), runDestination: .macOS) { results in
            results.checkNoDiagnostics()
            results.checkTask(.matchRuleType("Libtool")) { task in
                task.checkCommandLineMatches([.and(.suffix("args.resp"), .prefix("@"))])
                task.checkCommandLineDoesNotContain("-filelist")
            }
            results.checkNoTask(.matchRuleType("WriteAuxiliaryFile"), .matchRuleItemPattern(.suffix(".LinkFileList")))
        }
    }
}
