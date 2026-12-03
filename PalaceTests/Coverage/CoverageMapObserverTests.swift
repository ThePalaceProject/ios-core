import CryptoKit
import MachO
import XCTest
@testable import Palace

/// The test-impact map is only as good as these records: a class that runs a
/// function must name that function's counters, and nothing is written when
/// the map was not asked for.
final class CoverageMapObserverTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("CoverageMapObserverTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    func testInstall_WithoutDirectoryVariable_RegistersNothing() {
        var registered: [XCTestObservation] = []

        let absent = CoverageMapObserver.install(environment: [:], register: { registered.append($0) })
        let empty = CoverageMapObserver.install(environment: [CoverageMapObserver.directoryKey: ""],
                                                register: { registered.append($0) })

        XCTAssertNil(absent)
        XCTAssertNil(empty)
        XCTAssertTrue(registered.isEmpty)
    }

    func testInstall_WithDirectoryVariable_RegistersAndWritesTheLaunchRecord() throws {
        _ = try instrumentedImage()
        var registered: [XCTestObservation] = []

        let observer = CoverageMapObserver.install(
            environment: [CoverageMapObserver.directoryKey: directory.path], register: { registered.append($0) })

        XCTAssertNotNil(observer)
        XCTAssertEqual(registered.count, 1)
        let launch = try String(contentsOf: directory.appendingPathComponent("_launch.idx"), encoding: .utf8)
        XCTAssertTrue(launch.hasPrefix("# uuid "), launch.prefix(80).description)
        XCTAssertGreaterThan(Self.indices(in: launch).count, 0, "app launch runs app code")
    }

    func testClassSuiteEnd_AfterTheClassCallsAFunction_RecordsThatFunctionsCounters() throws {
        let image = try instrumentedImage()
        let counters = try XCTUnwrap(image.counterRange(ofFunctionNamed: Self.catcherProfileName),
                                     "the catcher is not in the app image's profile data")
        let observer = CoverageMapObserver(directory: directory, image: image)
        observer.recordClass(named: "Before")

        _ = TPPObjCExceptionCatcher.catchException {}
        observer.testSuiteDidFinish(classSuite(named: "PalaceTests.Caller"))
        observer.testSuiteDidFinish(classSuite(named: "Bystander"))

        let caller = try Self.indices(inFile: directory.appendingPathComponent("Caller.idx"))
        let bystander = try Self.indices(inFile: directory.appendingPathComponent("Bystander.idx"))
        XCTAssertTrue(caller.contains(counters.lowerBound), "the entry counter of a function the class called")
        XCTAssertFalse(bystander.contains(counters.lowerBound), "a class that did not call it")
        let header = try String(contentsOf: directory.appendingPathComponent("Caller.idx"), encoding: .utf8)
            .split(separator: "\n").first.map(String.init)
        XCTAssertEqual(header, "# uuid \(image.uuid) counters \(image.counters.count)")
    }

    func testSuiteEnd_ForASuiteOfSuites_WritesNothing() throws {
        let image = try instrumentedImage()
        let observer = CoverageMapObserver(directory: directory, image: image)
        let bundle = XCTestSuite(name: "PalaceTests.xctest")
        bundle.addTest(classSuite(named: "Inner"))

        observer.testSuiteDidFinish(bundle)

        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), [])
    }

    func testClassSuiteEnd_WhenTheClassFinishesTwice_KeepsBothRecords() throws {
        let image = try instrumentedImage()
        let observer = CoverageMapObserver(directory: directory, image: image)

        observer.testSuiteDidFinish(classSuite(named: "Twice"))
        observer.testSuiteDidFinish(classSuite(named: "Twice"))

        let text = try String(contentsOf: directory.appendingPathComponent("Twice.idx"), encoding: .utf8)
        XCTAssertEqual(text.components(separatedBy: "# uuid ").count - 1, 2)
    }

    func testRecord_FromTwoObserversOnOneDirectory_KeepsBoth() throws {
        let image = try instrumentedImage()
        let first = CoverageMapObserver(directory: directory, image: image)
        let second = CoverageMapObserver(directory: directory, image: image)

        first.recordClass(named: CoverageMapObserver.launchRecordName)
        second.recordClass(named: CoverageMapObserver.launchRecordName)

        let text = try String(contentsOf: directory.appendingPathComponent("_launch.idx"), encoding: .utf8)
        XCTAssertEqual(text.components(separatedBy: "# uuid ").count - 1, 2)
        XCTAssertGreaterThan(Self.indices(in: text).count, 0)
    }

    // MARK: - Helpers

    /// The instrumented app image. A run with code coverage off (the noDRM
    /// scheme's test action) has no image with profile counters at all, and
    /// skips with that reason; a run where some image has counters but the
    /// app image is not found fails.
    private func instrumentedImage() throws -> ProfileCounterImage {
        if let image = ProfileCounterImage.find() { return image }
        let anyCounters = (0..<_dyld_image_count()).contains { i in
            guard let header = _dyld_get_image_header(i), header.pointee.magic == MH_MAGIC_64 else { return false }
            var size: UInt = 0
            let header64 = UnsafeRawPointer(header).assumingMemoryBound(to: mach_header_64.self)
            return getsectiondata(header64, "__DATA", "__llvm_prf_cnts", &size) != nil && size > 0
        }
        if !anyCounters {
            throw XCTSkip("code coverage is off in this run, so no image has profile counters")
        }
        XCTFail("coverage is on but the app image has no profile counters")
        throw XCTSkip("no app image to test")
    }

    private func classSuite(named name: String) -> XCTestSuite {
        let suite = XCTestSuite(name: name)
        suite.addTest(self)
        return suite
    }

    /// The profile name clang gives a method in a .mm file: internal linkage,
    /// so the file name is a prefix.
    private static let catcherProfileName =
        "TPPObjCExceptionCatcher.mm:+[TPPObjCExceptionCatcher catchExceptionInBlock:]"

    private static func indices(in text: String) -> Set<Int> {
        Set(text.split(separator: "\n").compactMap { $0.hasPrefix("#") ? nil : Int($0) })
    }

    private static func indices(inFile url: URL) throws -> Set<Int> {
        indices(in: try String(contentsOf: url, encoding: .utf8))
    }
}

private extension ProfileCounterImage {
    /// The counters of the function with this profile name, from its
    /// `__llvm_prf_data` record (64 bytes: NameRef, the low 8 bytes of the
    /// name's MD5, at 0; CounterPtr, relative to the record, at 16;
    /// NumCounters at 48). The record's function pointer is not filled in
    /// without value profiling, so the name is the only key.
    func counterRange(ofFunctionNamed name: String) -> Range<Int>? {
        guard let base = records.baseAddress, let countersBase = counters.baseAddress else { return nil }
        let nameRef = Insecure.MD5.hash(data: Data(name.utf8)).withUnsafeBytes { $0.loadUnaligned(as: UInt64.self) }
        let recordSize = 64
        for offset in stride(from: 0, to: records.count - recordSize + 1, by: recordSize) {
            let record = base + offset
            guard UInt64(littleEndian: record.loadUnaligned(fromByteOffset: 0, as: UInt64.self)) == nameRef else { continue }
            let relative = record.loadUnaligned(fromByteOffset: 16, as: Int.self)
            let first = (Int(bitPattern: record) + relative - Int(bitPattern: UnsafeRawPointer(countersBase))) / 8
            let count = Int(record.loadUnaligned(fromByteOffset: 48, as: UInt32.self))
            return first..<(first + count)
        }
        return nil
    }
}
