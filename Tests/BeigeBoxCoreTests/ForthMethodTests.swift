import XCTest
@testable import BeigeBoxCore

final class ForthMethodTests: XCTestCase {
    private func fixture() -> Forth {
        let forth = Forth()
        forth.read = { _, width in
            XCTAssertEqual(width, 1)
            return 109 // m
        }
        forth.instancePackage = { handle in
            switch handle {
            case 100: return 3
            case 200: return 4
            default: return nil
            }
        }
        return forth
    }
    func testMemoryClaimConsumesAddressOnlyForExactAllocation() throws {
        let forth = fixture()
        var requests: [[UInt32]] = []
        let methods = forth.memoryMethods(claim: { address, size, alignment in
            requests.append([address, size, alignment])
            return 4096
        }, release: { _, _ in true })
        let claim = try XCTUnwrap(methods["claim"])
        XCTAssertEqual(try forth.interpret("99 8192 16 0 \(claim) execute", results: 2), [4096, 99])
        XCTAssertEqual(try forth.interpret("77 16 8 \(claim) execute", results: 2), [4096, 77])
        XCTAssertEqual(requests, [[8192, 16, 0], [0, 16, 8]])
    }

    func testMemoryReleaseArgumentsAndPackageLocalNames() throws {
        let forth = fixture()
        var released: [UInt32] = []
        let methods = forth.memoryMethods(claim: { _, _, _ in 0 }, release: { address, size in
            released = [address, size]
            return true
        })
        let release = try XCTUnwrap(methods["release"])
        XCTAssertEqual(try forth.interpret("99 8192 16 \(release) execute", results: 1), [99])
        XCTAssertEqual(released, [8192, 16])
        for name in ["claim", "release"] {
            XCTAssertThrowsError(try forth.interpret(name)) { error in
                XCTAssertEqual((error as? Forth.Fault)?.code, -13)
            }
        }
    }

    func testMemoryMethodUnderflowNeverCallsHost() throws {
        let forth = fixture()
        var calls = 0
        let methods = forth.memoryMethods(claim: { _, _, _ in calls += 1; return 0 },
                                          release: { _, _ in calls += 1; return true })
        for (name, arguments) in [("claim", ""), ("claim", "8"), ("claim", "16 0"),
                                  ("release", ""), ("release", "8192")] {
            let token = try XCTUnwrap(methods[name])
            XCTAssertThrowsError(try forth.interpret("\(arguments) \(token) execute")) { error in
                XCTAssertEqual((error as? Forth.Fault)?.code, -4)
            }
            XCTAssertTrue(forth.stack.isEmpty)
        }
        XCTAssertEqual(calls, 0)
    }

    func testMemoryMethodFailuresRestoreStackAndInstance() throws {
        let forth = fixture()
        let methods = forth.memoryMethods(claim: { _, _, _ in nil }, release: { _, _ in false })
        _ = try forth.interpret("77 to my-self 12 13 >r")
        for (name, arguments, code) in [("claim", "16 8", Int32(-1)), ("release", "8192 16", Int32(-9))] {
            let token = try XCTUnwrap(methods[name])
            forth.findMethod = { _, _ in token }
            XCTAssertThrowsError(try forth.interpret("\(arguments) 0 1 100 $call-method")) { error in
                XCTAssertEqual((error as? Forth.Fault)?.code, code)
            }
            XCTAssertEqual(forth.stack, [12])
            XCTAssertEqual(try forth.interpret("my-self", results: 1), [77])
        }
        XCTAssertEqual(try forth.interpret("r>", results: 1), [13])
    }

    func testMemoryMethodBudgetStopsBeforeHostCallback() throws {
        let forth = fixture()
        var calls = 0
        let methods = forth.memoryMethods(claim: { _, _, _ in calls += 1; return 0 }, release: { _, _ in true })
        let claim = try XCTUnwrap(methods["claim"])
        _ = try forth.interpret("16 8 \(claim)")
        XCTAssertThrowsError(try forth.interpret("execute", budget: 0)) { error in
            XCTAssertEqual((error as? Forth.Fault)?.code, -256)
        }
        XCTAssertEqual(calls, 0)
        XCTAssertEqual(forth.stack, [16, 8, claim])
    }



    func testArgumentsResultsAndContext() throws {
        let forth = fixture()
        _ = try forth.interpret(": method + my-self ; 77 to my-self")
        let token = try forth.interpret("' method", results: 1)[0]
        forth.findMethod = { package, name in
            XCTAssertEqual(package, 3)
            XCTAssertEqual(name, "m")
            return token
        }
        XCTAssertEqual(try forth.interpret("10 20 0 1 100 $call-method my-self", results: 3), [77, 100, 30])
        XCTAssertTrue(forth.stack.isEmpty)
    }

    func testNestedMethodsRestoreEachContext() throws {
        let forth = fixture()
        _ = try forth.interpret(": inner my-self ; : outer my-self 0 1 200 $call-method my-self ;")
        let inner = try forth.interpret("' inner", results: 1)[0]
        let outer = try forth.interpret("' outer", results: 1)[0]
        forth.findMethod = { package, _ in package == 3 ? outer : inner }
        XCTAssertEqual(try forth.interpret("0 1 100 $call-method my-self", results: 4), [0, 100, 200, 100])
    }

    func testNestedFaultRestoresContextAndBothStacks() throws {
        let forth = fixture()
        _ = try forth.interpret(": inner 99 to my-self 42 >r -7 throw ; : outer 0 1 200 $call-method ; 77 to my-self 12 13 >r")
        let inner = try forth.interpret("' inner", results: 1)[0]
        let outer = try forth.interpret("' outer", results: 1)[0]
        forth.findMethod = { package, _ in package == 3 ? outer : inner }
        XCTAssertThrowsError(try forth.interpret("0 1 100 $call-method")) { error in
            XCTAssertEqual((error as? Forth.Fault)?.code, -7)
        }
        XCTAssertEqual(forth.stack, [12])
        XCTAssertEqual(try forth.interpret("my-self r>", results: 2), [13, 77])
    }

    func testMissingProvidersInstancesMethodsAndBadTokens() throws {
        let forth = fixture()
        func fails(_ code: Int32) throws {
            XCTAssertThrowsError(try forth.interpret("0 1 100 $call-method")) { error in
                XCTAssertEqual((error as? Forth.Fault)?.code, code)
            }
            XCTAssertTrue(forth.stack.isEmpty)
            XCTAssertEqual(try forth.interpret("my-self", results: 1), [0])
        }
        try fails(-21)
        forth.findMethod = { _, _ in nil }
        try fails(-13)
        for token: UInt32 in [0, .max] {
            forth.findMethod = { _, _ in token }
            try fails(-9)
        }
        forth.findMethod = { _, _ in throw Forth.Fault(code: -123, description: "fixture") }
        try fails(-123)
        forth.instancePackage = { _ in nil }
        try fails(-9)
        forth.instancePackage = nil
        try fails(-21)
    }

    func testNameBoundsAndUnderflowDoNotInvokeMethodProvider() throws {
        let forth = fixture()
        var lookups = 0
        forth.findMethod = { _, _ in lookups += 1; return nil }
        for source in ["$call-method", "1 $call-method", "0 1 $call-method",
                       "h# ffffffff 2 100 $call-method", "0 65537 100 $call-method"] {
            XCTAssertThrowsError(try forth.interpret(source))
            XCTAssertTrue(forth.stack.isEmpty)
        }
        forth.read = { _, _ in 0 }
        XCTAssertThrowsError(try forth.interpret("0 1 100 $call-method"))
        XCTAssertEqual(lookups, 0)
    }

    func testRecursionAndLoopsKeepExistingLimits() throws {
        let forth = fixture()
        _ = try forth.interpret(": recursive 0 1 100 $call-method ; : looping begin 1 drop again ;")
        let recursive = try forth.interpret("' recursive", results: 1)[0]
        let looping = try forth.interpret("' looping", results: 1)[0]
        forth.findMethod = { _, _ in recursive }
        XCTAssertThrowsError(try forth.interpret("0 1 100 $call-method")) { error in
            XCTAssertEqual((error as? Forth.Fault)?.code, -5)
        }
        forth.findMethod = { _, _ in looping }
        XCTAssertThrowsError(try forth.interpret("0 1 100 $call-method", budget: 100)) { error in
            XCTAssertEqual((error as? Forth.Fault)?.code, -256)
        }
        XCTAssertEqual(try forth.interpret("my-self", results: 1), [0])
        XCTAssertTrue(forth.stack.isEmpty)
    }

    func testClientIsolationAndCompiledMethodCall() throws {
        let forth = fixture()
        _ = try forth.interpret(": method 1+ my-self ; : caller 0 1 100 $call-method ; 73")
        let token = try forth.interpret("' method", results: 1)[0]
        forth.findMethod = { _, _ in token }
        XCTAssertEqual(try forth.clientInterpret("caller", arguments: [9], results: 2), [100, 10])
        XCTAssertEqual(forth.stack, [73])
        XCTAssertEqual(try forth.interpret("my-self", results: 1), [0])
    }

    func testMethodStackOverflowRestoresContext() throws {
        let forth = fixture()
        _ = try forth.interpret(": method begin 1 again ;")
        let token = try forth.interpret("' method", results: 1)[0]
        forth.findMethod = { _, _ in token }
        XCTAssertThrowsError(try forth.interpret("0 1 100 $call-method")) { error in
            XCTAssertEqual((error as? Forth.Fault)?.code, -3)
        }
        XCTAssertTrue(forth.stack.isEmpty)
        XCTAssertEqual(try forth.interpret("my-self", results: 1), [0])
    }
}
