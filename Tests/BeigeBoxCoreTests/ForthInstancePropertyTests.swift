import XCTest
@testable import BeigeBoxCore

final class ForthInstancePropertyTests: XCTestCase {
    private func fixture() -> Forth {
        let forth = Forth()
        forth.read = { _, width in
            XCTAssertEqual(width, 1)
            return 112 // p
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

    func testPresentMissingAndEmptyProperties() throws {
        let forth = fixture()
        _ = try forth.interpret("100 to my-self")
        forth.packageProperty = { package, name in
            XCTAssertEqual(package, 3)
            XCTAssertEqual(name, "p")
            return (4096, 4)
        }
        XCTAssertEqual(try forth.interpret("0 1 get-my-property", results: 3), [0, 4, 4096])
        forth.packageProperty = { _, _ in (8192, 0) }
        XCTAssertEqual(try forth.interpret("0 1 get-my-property", results: 3), [0, 0, 8192])
        forth.packageProperty = { _, _ in nil }
        XCTAssertEqual(try forth.interpret("0 1 get-my-property", results: 1), [.max])
        XCTAssertTrue(forth.stack.isEmpty)
    }

    func testMissingProvidersAndInvalidInstances() throws {
        let forth = fixture()
        _ = try forth.interpret("100 to my-self 77 88 >r")
        func fails(_ code: Int32) throws {
            XCTAssertThrowsError(try forth.interpret("0 1 get-my-property")) { error in
                XCTAssertEqual((error as? Forth.Fault)?.code, code)
            }
            XCTAssertEqual(forth.stack, [77])
        }
        try fails(-21)
        var lookups = 0
        forth.packageProperty = { _, _ in lookups += 1; return nil }
        for handle in [0, 99] {
            _ = try forth.interpret("\(handle) to my-self")
            try fails(-9)
        }
        XCTAssertEqual(lookups, 0)
        forth.instancePackage = nil
        try fails(-21)
        XCTAssertEqual(try forth.interpret("r>", results: 1), [88])
    }

    func testProviderFaultsPropagateAndRestoreStacks() throws {
        let forth = fixture()
        _ = try forth.interpret("100 to my-self 77 88 >r")
        forth.packageProperty = { _, _ in throw Forth.Fault(code: -123, description: "fixture") }
        XCTAssertThrowsError(try forth.interpret("0 1 get-my-property")) { error in
            XCTAssertEqual((error as? Forth.Fault)?.code, -123)
        }
        forth.instancePackage = { _ in throw Forth.Fault(code: -124, description: "fixture") }
        XCTAssertThrowsError(try forth.interpret("0 1 get-my-property")) { error in
            XCTAssertEqual((error as? Forth.Fault)?.code, -124)
        }
        XCTAssertEqual(forth.stack, [77])
        XCTAssertEqual(try forth.interpret("my-self r>", results: 2), [88, 100])
    }

    func testMalformedNamesAndUnderflowDoNotLookupProperties() throws {
        let forth = fixture()
        _ = try forth.interpret("100 to my-self")
        var lookups = 0
        forth.packageProperty = { _, _ in lookups += 1; return nil }
        for source in ["get-my-property", "1 get-my-property",
                       "h# ffffffff 2 get-my-property", "0 65537 get-my-property"] {
            XCTAssertThrowsError(try forth.interpret(source))
            XCTAssertTrue(forth.stack.isEmpty)
        }
        forth.read = { _, _ in 0 }
        XCTAssertThrowsError(try forth.interpret("0 1 get-my-property"))
        XCTAssertEqual(lookups, 0)
    }

    func testNestedMethodsLookupTheirOwnPackagesAndRestoreContext() throws {
        let forth = fixture()
        _ = try forth.interpret(": inner 0 1 get-my-property ; : outer 0 1 get-my-property 0 1 200 $call-method 0 1 get-my-property ; 77 to my-self")
        let inner = try forth.interpret("' inner", results: 1)[0]
        let outer = try forth.interpret("' outer", results: 1)[0]
        forth.findMethod = { package, _ in package == 3 ? outer : inner }
        var packages: [UInt32] = []
        forth.packageProperty = { package, name in
            XCTAssertEqual(name, "p")
            packages.append(package)
            return (package * 1000, 4)
        }
        XCTAssertEqual(try forth.interpret("0 1 100 $call-method my-self", results: 10),
                       [77, 0, 4, 3000, 0, 4, 4000, 0, 4, 3000])
        XCTAssertEqual(packages, [3, 4, 3])
        XCTAssertTrue(forth.stack.isEmpty)
    }

    func testMethodPropertyFaultRestoresContext() throws {
        let forth = fixture()
        _ = try forth.interpret(": method 0 1 get-my-property ; 77 to my-self 12 13 >r")
        let token = try forth.interpret("' method", results: 1)[0]
        forth.findMethod = { _, _ in token }
        forth.packageProperty = { _, _ in throw Forth.Fault(code: -123, description: "fixture") }
        XCTAssertThrowsError(try forth.interpret("0 1 100 $call-method")) { error in
            XCTAssertEqual((error as? Forth.Fault)?.code, -123)
        }
        XCTAssertEqual(forth.stack, [12])
        XCTAssertEqual(try forth.interpret("my-self r>", results: 2), [13, 77])
    }

    func testClientCallsAndExecutionTokens() throws {
        let forth = fixture()
        _ = try forth.interpret("100 to my-self : property 0 1 get-my-property ; 73")
        forth.packageProperty = { _, _ in (4096, 4) }
        XCTAssertEqual(try forth.clientInterpret("property", arguments: [], results: 3), [0, 4, 4096])
        XCTAssertEqual(forth.stack, [73])
        XCTAssertEqual(try forth.interpret("0 1 ' get-my-property execute", results: 3), [0, 4, 4096])
        XCTAssertEqual(forth.stack, [73])
    }
}
