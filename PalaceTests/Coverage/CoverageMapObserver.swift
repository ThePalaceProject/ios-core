import Foundation
import MachO
import XCTest

/// Records which app code each test class runs, for the file -> test class map
/// that test selection reads (docs/architecture/ci-test-selection.md).
/// Inactive unless the test process has `PALACE_COVERAGE_MAP_DIR`; xcodebuild
/// passes it from `TEST_RUNNER_PALACE_COVERAGE_MAP_DIR`.
///
/// Counters are compared with a copy taken at the previous class end, never
/// reset, so the run's code coverage report stays whole. Code that runs once
/// per process (a lazy static, a singleton's setup) is credited only to the
/// first class that reaches it; the doc says what covers the later ones.
final class CoverageMapObserver: NSObject, XCTestObservation {
    static let directoryKey = "PALACE_COVERAGE_MAP_DIR"
    /// Counters that moved before the first class: app launch and bundle setup.
    static let launchRecordName = "_launch"

    /// XCTest holds observers weakly. Every observer `install` makes stays
    /// alive, so a second install (a test of this type) cannot drop the first.
    private static let retained = LockIsolated<[CoverageMapObserver]>([])

    private let directory: URL
    private let image: ProfileCounterImage
    private var baseline: [UInt64]

    init(directory: URL, image: ProfileCounterImage) {
        self.directory = directory
        self.image = image
        self.baseline = Array(repeating: 0, count: image.counters.count)
        super.init()
    }

    /// Registers an observer when the environment names a directory. The first
    /// record, `_launch`, holds every counter that moved before this call.
    @discardableResult
    static func install(environment: [String: String] = ProcessInfo.processInfo.environment,
                        register: (XCTestObservation) -> Void = { XCTestObservationCenter.shared.addTestObserver($0) })
        -> CoverageMapObserver? {
        guard let path = environment[directoryKey], !path.isEmpty else { return nil }
        guard let image = ProfileCounterImage.find() else {
            // The map builder fails without a `_launch` record, so a run that
            // cannot read the counters never yields a map.
            NSLog("CoverageMapObserver: no instrumented app image; is code coverage on?")
            return nil
        }
        let directory = URL(fileURLWithPath: path, isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            NSLog("CoverageMapObserver: cannot create \(path): \(error)")
            return nil
        }
        let observer = CoverageMapObserver(directory: directory, image: image)
        observer.recordClass(named: launchRecordName)
        retained.withValue { $0.append(observer) }
        register(observer)
        return observer
    }

    func testSuiteDidFinish(_ testSuite: XCTestSuite) {
        // A class's suite holds its test cases; the bundle and the run
        // suites hold other suites.
        guard testSuite.tests.contains(where: { $0 is XCTestCase }) else { return }
        let name = testSuite.name.split(separator: ".").last.map(String.init) ?? testSuite.name
        recordClass(named: name)
    }

    /// Appends the index of every counter that changed since the last record
    /// to `<directory>/<name>.idx`, under a header naming the image.
    func recordClass(named name: String) {
        let current = Array(image.counters)
        var lines = "# uuid \(image.uuid) counters \(current.count)\n"
        for index in current.indices where current[index] != baseline[index] {
            lines += "\(index)\n"
        }
        baseline = current
        append(lines, to: directory.appendingPathComponent("\(name).idx"))
    }

    /// One `write(2)` on an `O_APPEND` descriptor, so records from several
    /// test processes (parallel clones all write `_launch.idx`) and from a
    /// class that finishes more than once never overwrite each other.
    private func append(_ text: String, to file: URL) {
        let bytes = Array(text.utf8)
        let fd = open(file.path, O_WRONLY | O_CREAT | O_APPEND, 0o644)
        guard fd >= 0 else {
            NSLog("CoverageMapObserver: cannot open \(file.path): errno \(errno)")
            return
        }
        defer { close(fd) }
        let written = bytes.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
        if written != bytes.count {
            NSLog("CoverageMapObserver: wrote \(written) of \(bytes.count) bytes to \(file.path)")
        }
    }
}

/// The profile counters of the instrumented app image. The app's code is in
/// `Palace.debug.dylib` in a debug build, and every instrumented image keeps
/// its own `__llvm_prf_cnts`, so the test bundle's counters say nothing about it.
struct ProfileCounterImage {
    let counters: UnsafeMutableBufferPointer<UInt64>
    /// `__llvm_prf_data`: one record per function, naming its counters.
    let records: UnsafeRawBufferPointer
    /// LC_UUID as lowercase hex, which the map builder checks against the binary.
    let uuid: String

    static let imageSuffixes = ["/Palace.debug.dylib", "/Palace.app/Palace"]

    static func find() -> ProfileCounterImage? {
        for suffix in imageSuffixes {
            for i in 0..<_dyld_image_count() {
                guard let cName = _dyld_get_image_name(i), String(cString: cName).hasSuffix(suffix),
                      let header = _dyld_get_image_header(i) else { continue }
                if let image = ProfileCounterImage(header: header) { return image }
            }
        }
        return nil
    }

    init?(header: UnsafePointer<mach_header>) {
        guard header.pointee.magic == MH_MAGIC_64 else { return nil }
        let header64 = UnsafeRawPointer(header).assumingMemoryBound(to: mach_header_64.self)
        var size: UInt = 0
        guard let cnts = getsectiondata(header64, "__DATA", "__llvm_prf_cnts", &size), size >= 8 else { return nil }
        counters = UnsafeMutableBufferPointer(
            start: UnsafeMutableRawPointer(cnts).assumingMemoryBound(to: UInt64.self), count: Int(size) / 8)
        var dataSize: UInt = 0
        guard let data = getsectiondata(header64, "__DATA", "__llvm_prf_data", &dataSize) else { return nil }
        records = UnsafeRawBufferPointer(start: data, count: Int(dataSize))
        guard let uuid = Self.uuid(of: header64) else { return nil }
        self.uuid = uuid
    }

    private static func uuid(of header: UnsafePointer<mach_header_64>) -> String? {
        var command = UnsafeRawPointer(header) + MemoryLayout<mach_header_64>.size
        for _ in 0..<header.pointee.ncmds {
            let load = command.load(as: load_command.self)
            if load.cmd == UInt32(LC_UUID) {
                let bytes = withUnsafeBytes(of: command.load(as: uuid_command.self).uuid) { Array($0) }
                return bytes.map { String(format: "%02x", $0) }.joined()
            }
            command += Int(load.cmdsize)
        }
        return nil
    }
}
