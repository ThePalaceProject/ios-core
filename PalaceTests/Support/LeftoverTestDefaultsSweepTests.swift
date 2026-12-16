import XCTest

/// The sweep runs against the simulator's real preferences, so it must delete only empty
/// files that belong to a throwaway test suite.
final class LeftoverTestDefaultsSweepTests: XCTestCase {

    private var directory: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("sweep-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: directory)
        directory = nil
        try super.tearDownWithError()
    }

    private func write(_ values: [String: Any], named name: String) throws {
        let data = try PropertyListSerialization.data(fromPropertyList: values, format: .binary, options: 0)
        try data.write(to: directory.appendingPathComponent(name))
    }

    private func remainingFiles() throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted()
    }

    func testRun_DeletesEmptySuiteFiles() throws {
        try write([:], named: "SomeTests.\(UUID().uuidString).plist")
        try write([:], named: "test-\(UUID().uuidString).plist")

        XCTAssertEqual(LeftoverTestDefaultsSweep.run(in: directory), 2)
        XCTAssertEqual(try remainingFiles(), [])
    }

    func testRun_KeepsASuiteFileThatHoldsAValue() throws {
        let name = "SomeTests.\(UUID().uuidString).plist"
        try write(["key": "value"], named: name)

        XCTAssertEqual(LeftoverTestDefaultsSweep.run(in: directory), 0)
        XCTAssertEqual(try remainingFiles(), [name])
    }

    func testRun_KeepsAnEmptyFileWithAFixedName() throws {
        try write([:], named: "org.thepalaceproject.palace.plist")

        XCTAssertEqual(LeftoverTestDefaultsSweep.run(in: directory), 0)
        XCTAssertEqual(try remainingFiles(), ["org.thepalaceproject.palace.plist"])
    }

    func testRun_KeepsFilesItCannotReadAsPreferences() throws {
        let unreadable = "\(UUID().uuidString).plist", other = "\(UUID().uuidString).json"
        try Data("not a property list".utf8).write(to: directory.appendingPathComponent(unreadable))
        try write([:], named: other)

        XCTAssertEqual(LeftoverTestDefaultsSweep.run(in: directory), 0)
        XCTAssertEqual(try remainingFiles(), [unreadable, other].sorted())
    }

    func testRun_WhenTheFolderIsMissing_DeletesNothing() {
        XCTAssertEqual(LeftoverTestDefaultsSweep.run(in: directory.appendingPathComponent("missing")), 0)
    }
}
