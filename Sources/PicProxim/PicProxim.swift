import Foundation
import Vision
import ImageIO
import SQLite3
import CoreImage

private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

@main
struct PicProxim {
    static func main() {
        do {
            let arguments = Array(CommandLine.arguments.dropFirst())
            guard let command = arguments.first else {
                print(Help.text)
                return
            }

            switch command {
            case "scan":
                let options = try ScanOptions.parse(Array(arguments.dropFirst()))
                let scanner = DirectoryScanner(options: options)
                let results = try scanner.scan()
                Reporter(options: options).print(results)

            case "--help", "-h", "help":
                print(Help.text)

            default:
                throw AppError.unknownCommand(command)
            }
        } catch {
            fputs("error: \(error)\n", stderr)
            fputs("\n\(Help.text)\n", stderr)
            exit(1)
        }
    }
}

private enum Help {
    static let text = """
    PicProxim — near-duplicate photo finder (Vision feature prints)

    Usage:
      PicProxim scan --dir <folder> [--threshold <float>] [--gap-minutes <int>] [--extensions <csv>] [--print-pairs <true|false>] [--cache <path>] [--best-only]

    Examples:
      PicProxim scan --dir \"/path/to/images\" --threshold 0.35 --gap-minutes 10
      PicProxim scan --dir \"/path/to/images\" --cache \"./picproxim.sqlite\" --best-only

    """
}

private enum AppError: LocalizedError, CustomStringConvertible {
    case missingFlag(String)
    case missingValue(String)
    case invalidValue(flag: String, value: String)
    case unknownCommand(String)
    case notADirectory(URL)

    var description: String {
        switch self {
        case .missingFlag(let flag):
            return "Missing required flag: \(flag)"
        case .missingValue(let flag):
            return "Missing value for flag: \(flag)"
        case .invalidValue(let flag, let value):
            return "Invalid value for \(flag): \(value)"
        case .unknownCommand(let command):
            return "Unknown command: \(command)"
        case .notADirectory(let url):
            return "Not a directory: \(url.path)"
        }
    }

    var errorDescription: String? { description }
}

private struct ScanOptions: Sendable {
    let directory: URL
    let threshold: Float
    let gapMinutes: Int
    let extensions: Set<String>
    let printPairs: Bool
    let cachePath: String?
    let bestOnly: Bool

    static func parse(_ args: [String]) throws -> ScanOptions {
        var dirPath: String?
        var threshold: Float = 0.35
        var gapMinutes: Int = 10
        var extensions: Set<String> = ["jpg", "jpeg", "png", "heic", "tif", "tiff"]
        var printPairs: Bool = true
        var cachePath: String? = nil
        var bestOnly: Bool = false

        var index = 0
        func requireValue(for flag: String) throws -> String {
            let valueIndex = index + 1
            guard valueIndex < args.count else { throw AppError.missingValue(flag) }
            return args[valueIndex]
        }

        while index < args.count {
            let arg = args[index]
            switch arg {
            case "--dir":
                dirPath = try requireValue(for: arg)
                index += 2

            case "--threshold":
                let raw = try requireValue(for: arg)
                guard let parsed = Float(raw) else { throw AppError.invalidValue(flag: arg, value: raw) }
                threshold = parsed
                index += 2

            case "--gap-minutes":
                let raw = try requireValue(for: arg)
                guard let parsed = Int(raw) else { throw AppError.invalidValue(flag: arg, value: raw) }
                gapMinutes = parsed
                index += 2

            case "--extensions":
                let raw = try requireValue(for: arg)
                extensions = Set(raw.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }.filter { !$0.isEmpty })
                if extensions.isEmpty { throw AppError.invalidValue(flag: arg, value: raw) }
                index += 2

            case "--print-pairs":
                let raw = try requireValue(for: arg).lowercased()
                switch raw {
                case "true", "1", "yes":
                    printPairs = true
                case "false", "0", "no":
                    printPairs = false
                default:
                    throw AppError.invalidValue(flag: arg, value: raw)
                }
                index += 2

            case "--cache":
                cachePath = try requireValue(for: arg)
                index += 2

            case "--best-only":
                bestOnly = true
                index += 1

            case "--help", "-h", "help":
                print(Help.text)
                exit(0)

            default:
                throw AppError.invalidValue(flag: "arg", value: arg)
            }
        }

        guard let dirPath else { throw AppError.missingFlag("--dir") }
        let dirURL = URL(fileURLWithPath: dirPath)
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: dirURL.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw AppError.notADirectory(dirURL)
        }

        return ScanOptions(
            directory: dirURL,
            threshold: threshold,
            gapMinutes: gapMinutes,
            extensions: extensions,
            printPairs: printPairs,
            cachePath: cachePath,
            bestOnly: bestOnly
        )
    }
}

private struct PhotoRecord: Sendable {
    let url: URL
    let timestamp: Date
    let modificationStamp: Int64
    let fileSize: Int64
}

private struct MatchPair: Sendable {
    let a: PhotoRecord
    let b: PhotoRecord
    let distance: Float
}

private struct ClusterResult: Sendable {
    let records: [PhotoRecord]
    let matches: [MatchPair]
}

private struct ScanResult: Sendable {
    let clusters: [ClusterResult]
    let options: ScanOptions
}

private struct DirectoryScanner {
    let options: ScanOptions

    func scan() throws -> ScanResult {
        let records = try loadRecords(directory: options.directory)
        let clusters = makeTimeClusters(records: records, gapMinutes: options.gapMinutes)

        let cache = try CacheDatabase.openIfConfigured(path: options.cachePath)

        var results: [ClusterResult] = []
        results.reserveCapacity(clusters.count)

        if #available(macOS 10.15, *) {
            let evaluator = SimilarityEvaluator(threshold: options.threshold, cache: cache)
            for cluster in clusters {
                let matches = try evaluator.findMatches(in: cluster)
                results.append(ClusterResult(records: cluster, matches: matches))
            }
        } else {
            throw AppError.invalidValue(flag: "os", value: "Vision feature prints require macOS 10.15+")
        }

        return ScanResult(clusters: results, options: options)
    }

    private func loadRecords(directory: URL) throws -> [PhotoRecord] {
        let fm = FileManager.default
        let keys: [URLResourceKey] = [.isDirectoryKey, .contentModificationDateKey, .fileSizeKey]
        guard let enumerator = fm.enumerator(at: directory, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles]) else {
            return []
        }

        var records: [PhotoRecord] = []
        for case let url as URL in enumerator {
            let ext = url.pathExtension.lowercased()
            guard options.extensions.contains(ext) else { continue }

            let resourceValues = try url.resourceValues(forKeys: Set(keys))
            if resourceValues.isDirectory == true { continue }

            let timestamp = resourceValues.contentModificationDate ?? Date.distantPast
            let stamp = Int64(timestamp.timeIntervalSince1970)
            let fileSize = Int64(resourceValues.fileSize ?? 0)
            records.append(PhotoRecord(url: url, timestamp: timestamp, modificationStamp: stamp, fileSize: fileSize))
        }

        records.sort { $0.timestamp < $1.timestamp }
        return records
    }

    private func makeTimeClusters(records: [PhotoRecord], gapMinutes: Int) -> [[PhotoRecord]] {
        guard !records.isEmpty else { return [] }

        let gapSeconds = Double(gapMinutes) * 60.0
        var clusters: [[PhotoRecord]] = []
        var current: [PhotoRecord] = [records[0]]

        for record in records.dropFirst() {
            let previous = current[current.count - 1]
            if record.timestamp.timeIntervalSince(previous.timestamp) > gapSeconds {
                clusters.append(current)
                current = [record]
            } else {
                current.append(record)
            }
        }

        clusters.append(current)
        return clusters
    }
}

@available(macOS 10.15, *)
private struct SimilarityEvaluator {
    let threshold: Float
    let cache: CacheDatabase?

    func findMatches(in records: [PhotoRecord]) throws -> [MatchPair] {
        guard records.count >= 2 else { return [] }

        let generator = FeaturePrintGenerator(cache: cache)

        var featurePrints: [VNFeaturePrintObservation] = []
        featurePrints.reserveCapacity(records.count)

        for record in records {
            featurePrints.append(try generator.featurePrint(for: record))
        }

        var matches: [MatchPair] = []
        for i in 0..<(records.count - 1) {
            for j in (i + 1)..<records.count {
                let (a, b) = CacheDatabase.orderedPair(records[i], records[j])

                if let cached = try cache?.readPairDistance(a: a, b: b, threshold: threshold) {
                    if cached <= threshold {
                        matches.append(MatchPair(a: records[i], b: records[j], distance: cached))
                    }
                    continue
                }

                var distance: Float = 0
                try featurePrints[i].computeDistance(&distance, to: featurePrints[j])
                try cache?.upsertPairDistance(a: a, b: b, distance: distance)

                if distance <= threshold {
                    matches.append(MatchPair(a: records[i], b: records[j], distance: distance))
                }
            }
        }

        matches.sort { $0.distance < $1.distance }
        return matches
    }
}

@available(macOS 10.15, *)
private struct FeaturePrintGenerator {
    let cache: CacheDatabase?

    func featurePrint(for record: PhotoRecord) throws -> VNFeaturePrintObservation {
        if let cachedData = try cache?.readFeaturePrint(path: record.url.path, modificationStamp: record.modificationStamp, fileSize: record.fileSize),
           let observation = try FeaturePrintCodec.decode(data: cachedData) {
            return observation
        }

        guard let cgImage = ImageLoader.loadCGImage(url: record.url) else {
            throw AppError.invalidValue(flag: "image", value: record.url.path)
        }

        let request = VNGenerateImageFeaturePrintRequest()
        let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
        try handler.perform([request])

        guard let fp = request.results?.first as? VNFeaturePrintObservation else {
            throw AppError.invalidValue(flag: "vision", value: "No feature print: \(record.url.lastPathComponent)")
        }

        let encoded = try FeaturePrintCodec.encode(observation: fp)
        try cache?.upsertFeaturePrint(path: record.url.path, modificationStamp: record.modificationStamp, fileSize: record.fileSize, data: encoded)

        return fp
    }
}

private enum ImageLoader {
    static func loadCGImage(url: URL) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceShouldCache: false,
            kCGImageSourceShouldAllowFloat: true,
        ]
        return CGImageSourceCreateImageAtIndex(source, 0, options as CFDictionary)
    }
}

private struct CacheDatabase {
    private let db: OpaquePointer

    private init(db: OpaquePointer) {
        self.db = db
    }

    static func openIfConfigured(path: String?) throws -> CacheDatabase? {
        guard let path, !path.isEmpty else { return nil }
        return try open(path: path)
    }

    static func open(path: String) throws -> CacheDatabase {
        var db: OpaquePointer?
        let flags = SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX
        if sqlite3_open_v2(path, &db, flags, nil) != SQLITE_OK {
            let message = String(cString: sqlite3_errmsg(db))
            throw AppError.invalidValue(flag: "--cache", value: message)
        }
        guard let db else { throw AppError.invalidValue(flag: "--cache", value: "Failed to open") }

        let cache = CacheDatabase(db: db)
        try cache.migrate()
        try cache.exec("PRAGMA journal_mode=WAL;")
        try cache.exec("PRAGMA synchronous=NORMAL;")
        return cache
    }

    func migrate() throws {
        try exec("""
        CREATE TABLE IF NOT EXISTS feature_prints (
          path TEXT NOT NULL,
          modification_stamp INTEGER NOT NULL,
          file_size INTEGER NOT NULL,
          data BLOB NOT NULL,
          PRIMARY KEY(path, modification_stamp, file_size)
        );
        """)

        try exec("""
        CREATE TABLE IF NOT EXISTS pair_distances (
          a_path TEXT NOT NULL,
          a_modification_stamp INTEGER NOT NULL,
          a_file_size INTEGER NOT NULL,
          b_path TEXT NOT NULL,
          b_modification_stamp INTEGER NOT NULL,
          b_file_size INTEGER NOT NULL,
          distance REAL NOT NULL,
          PRIMARY KEY(
            a_path, a_modification_stamp, a_file_size,
            b_path, b_modification_stamp, b_file_size
          )
        );
        """)
    }

    func readFeaturePrint(path: String, modificationStamp: Int64, fileSize: Int64) throws -> Data? {
        let sql = "SELECT data FROM feature_prints WHERE path=? AND modification_stamp=? AND file_size=?;"
        let stmt = try prepare(sql)
        defer { sqlite3_finalize(stmt) }

        sqlite3_bind_text(stmt, 1, path, -1, SQLITE_TRANSIENT)
        sqlite3_bind_int64(stmt, 2, modificationStamp)
        sqlite3_bind_int64(stmt, 3, fileSize)

        if sqlite3_step(stmt) == SQLITE_ROW {
            guard let ptr = sqlite3_column_blob(stmt, 0) else { return nil }
            let count = Int(sqlite3_column_bytes(stmt, 0))
            return Data(bytes: ptr, count: count)
        }
        return nil
    }

    func upsertFeaturePrint(path: String, modificationStamp: Int64, fileSize: Int64, data: Data) throws {
        let sql = """
        INSERT INTO feature_prints(path, modification_stamp, file_size, data)
        VALUES(?, ?, ?, ?)
        ON CONFLICT(path, modification_stamp, file_size) DO UPDATE SET data=excluded.data;
        """
        let stmt = try prepare(sql)
        defer { sqlite3_finalize(stmt) }

        sqlite3_bind_text(stmt, 1, path, -1, SQLITE_TRANSIENT)
        sqlite3_bind_int64(stmt, 2, modificationStamp)
        sqlite3_bind_int64(stmt, 3, fileSize)
        data.withUnsafeBytes { bytes in
            sqlite3_bind_blob(stmt, 4, bytes.baseAddress, Int32(bytes.count), SQLITE_TRANSIENT)
        }

        try stepDone(stmt)
    }

    func readPairDistance(a: PhotoRecord, b: PhotoRecord, threshold: Float) throws -> Float? {
        let sql = """
        SELECT distance FROM pair_distances
        WHERE a_path=? AND a_modification_stamp=? AND a_file_size=?
          AND b_path=? AND b_modification_stamp=? AND b_file_size=?
          AND distance <= ?;
        """
        let stmt = try prepare(sql)
        defer { sqlite3_finalize(stmt) }

        bind(record: a, prefix: "a", startIndex: 1, stmt: stmt)
        bind(record: b, prefix: "b", startIndex: 4, stmt: stmt)
        sqlite3_bind_double(stmt, 7, Double(threshold))

        if sqlite3_step(stmt) == SQLITE_ROW {
            return Float(sqlite3_column_double(stmt, 0))
        }
        return nil
    }

    func upsertPairDistance(a: PhotoRecord, b: PhotoRecord, distance: Float) throws {
        let sql = """
        INSERT INTO pair_distances(
          a_path, a_modification_stamp, a_file_size,
          b_path, b_modification_stamp, b_file_size,
          distance
        ) VALUES(?, ?, ?, ?, ?, ?, ?)
        ON CONFLICT(
          a_path, a_modification_stamp, a_file_size,
          b_path, b_modification_stamp, b_file_size
        ) DO UPDATE SET distance=excluded.distance;
        """

        let stmt = try prepare(sql)
        defer { sqlite3_finalize(stmt) }

        bind(record: a, prefix: "a", startIndex: 1, stmt: stmt)
        bind(record: b, prefix: "b", startIndex: 4, stmt: stmt)
        sqlite3_bind_double(stmt, 7, Double(distance))

        try stepDone(stmt)
    }

    static func orderedPair(_ left: PhotoRecord, _ right: PhotoRecord) -> (PhotoRecord, PhotoRecord) {
        if left.url.path < right.url.path { return (left, right) }
        if left.url.path > right.url.path { return (right, left) }
        if left.modificationStamp < right.modificationStamp { return (left, right) }
        if left.modificationStamp > right.modificationStamp { return (right, left) }
        if left.fileSize <= right.fileSize { return (left, right) }
        return (right, left)
    }

    private func bind(record: PhotoRecord, prefix: String, startIndex: Int32, stmt: OpaquePointer) {
        sqlite3_bind_text(stmt, startIndex, record.url.path, -1, SQLITE_TRANSIENT)
        sqlite3_bind_int64(stmt, startIndex + 1, record.modificationStamp)
        sqlite3_bind_int64(stmt, startIndex + 2, record.fileSize)
    }

    private func exec(_ sql: String) throws {
        if sqlite3_exec(db, sql, nil, nil, nil) != SQLITE_OK {
            let message = String(cString: sqlite3_errmsg(db))
            throw AppError.invalidValue(flag: "sqlite", value: message)
        }
    }

    private func prepare(_ sql: String) throws -> OpaquePointer {
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) != SQLITE_OK {
            let message = String(cString: sqlite3_errmsg(db))
            throw AppError.invalidValue(flag: "sqlite", value: message)
        }
        guard let stmt else { throw AppError.invalidValue(flag: "sqlite", value: "Failed to prepare") }
        return stmt
    }

    private func stepDone(_ stmt: OpaquePointer) throws {
        if sqlite3_step(stmt) != SQLITE_DONE {
            let message = String(cString: sqlite3_errmsg(db))
            throw AppError.invalidValue(flag: "sqlite", value: message)
        }
    }
}

@available(macOS 10.15, *)
private enum FeaturePrintCodec {
    static func encode(observation: VNFeaturePrintObservation) throws -> Data {
        return try NSKeyedArchiver.archivedData(withRootObject: observation, requiringSecureCoding: true)
    }

    static func decode(data: Data) throws -> VNFeaturePrintObservation? {
        return try NSKeyedUnarchiver.unarchivedObject(ofClass: VNFeaturePrintObservation.self, from: data)
    }
}

private struct Reporter {
    let options: ScanOptions

    func print(_ result: ScanResult) {
        let totalImages = result.clusters.reduce(0) { $0 + $1.records.count }
        let totalMatches = result.clusters.reduce(0) { $0 + $1.matches.count }

        Swift.print("Scanned: \(totalImages) images")
        Swift.print("Clusters: \(result.clusters.count) (gap: \(options.gapMinutes) min)")
        Swift.print("Matches: \(totalMatches) (threshold: \(options.threshold))")
        if let cachePath = options.cachePath { Swift.print("Cache: \(cachePath)") }
        Swift.print("")

        if #available(macOS 10.15, *), options.bestOnly {
            BestPhotoReporter(options: options).printBestPerGroup(result)
            return
        }

        for (index, cluster) in result.clusters.enumerated() {
            guard !cluster.matches.isEmpty else { continue }
            Swift.print("Cluster #\(index + 1): \(cluster.records.count) images, \(cluster.matches.count) matches")

            if options.printPairs {
                for match in cluster.matches {
                    Swift.print(String(format: "  %.4f  %@  <->  %@", match.distance, match.a.url.lastPathComponent, match.b.url.lastPathComponent))
                }
            }

            Swift.print("")
        }
    }
}

@available(macOS 10.15, *)
private struct BestPhotoReporter {
    let options: ScanOptions

    func printBestPerGroup(_ result: ScanResult) {
        let matcher = SimilarityGrouper(threshold: options.threshold)

        var groupIndex = 1
        for cluster in result.clusters {
            let groups = matcher.groups(records: cluster.records, matches: cluster.matches)
            for group in groups where group.count >= 2 {
                let scored = group.map { record in
                    (record, ImageScorer.score(url: record.url, timestamp: record.timestamp))
                }

                guard let best = scored.max(by: { $0.1.overall < $1.1.overall }) else { continue }

                Swift.print("Group #\(groupIndex) (\(group.count) images):")
                Swift.print(String(format: "  KEEP  %.3f  %@", best.1.overall, best.0.url.lastPathComponent))
                for (record, score) in scored.sorted(by: { $0.1.overall > $1.1.overall }) {
                    if record.url == best.0.url { continue }
                    Swift.print(String(format: "  DROP  %.3f  %@", score.overall, record.url.lastPathComponent))
                }
                Swift.print("")
                groupIndex += 1
            }
        }
    }
}

@available(macOS 10.15, *)
private struct SimilarityGrouper {
    let threshold: Float

    func groups(records: [PhotoRecord], matches: [MatchPair]) -> [[PhotoRecord]] {
        guard records.count >= 2 else { return [] }

        let indexByPath = Dictionary(uniqueKeysWithValues: records.enumerated().map { ($0.element.url.path, $0.offset) })
        var parent = Array(0..<records.count)

        func find(_ x: Int) -> Int {
            var x = x
            while parent[x] != x {
                parent[x] = parent[parent[x]]
                x = parent[x]
            }
            return x
        }

        func union(_ a: Int, _ b: Int) {
            let ra = find(a)
            let rb = find(b)
            if ra != rb { parent[rb] = ra }
        }

        for match in matches where match.distance <= threshold {
            guard let i = indexByPath[match.a.url.path], let j = indexByPath[match.b.url.path] else { continue }
            union(i, j)
        }

        var buckets: [Int: [PhotoRecord]] = [:]
        for i in 0..<records.count {
            buckets[find(i), default: []].append(records[i])
        }

        return buckets.values.sorted { $0.count > $1.count }
    }
}

@available(macOS 10.15, *)
private struct ImageScore: Sendable {
    let sharpness: Double
    let faceQuality: Double
    let resolution: Double
    let recency: Double

    var overall: Double {
        (sharpness * 0.25) + (faceQuality * 0.30) + (resolution * 0.20) + (recency * 0.10)
    }
}

@available(macOS 10.15, *)
private enum ImageScorer {
    static func score(url: URL, timestamp: Date) -> ImageScore {
        let cgImage = ImageLoader.loadCGImage(url: url)

        let sharpness = cgImage.flatMap { SharpnessScorer.score(cgImage: $0) } ?? 0
        let faceQuality = cgImage.flatMap { FaceQualityScorer.score(cgImage: $0) } ?? 0

        let resolution: Double
        if let cgImage {
            let px = Double(cgImage.width * cgImage.height)
            resolution = min(1.0, max(0.0, px / 12_000_000.0))
        } else {
            resolution = 0
        }

        let now = Date().timeIntervalSince1970
        let secondsAgo = max(0, now - timestamp.timeIntervalSince1970)
        let recency = max(0, 1.0 - (secondsAgo / (365.0 * 24.0 * 3600.0)))

        return ImageScore(sharpness: sharpness, faceQuality: faceQuality, resolution: resolution, recency: recency)
    }
}

@available(macOS 10.15, *)
private enum SharpnessScorer {
    static func score(cgImage: CGImage) -> Double {
        let ciImage = CIImage(cgImage: cgImage)
        let filter = CIFilter(name: "CILaplacian")
        filter?.setValue(ciImage, forKey: kCIInputImageKey)

        guard let output = filter?.outputImage else { return 0 }

        let context = CIContext(options: [.workingColorSpace: NSNull()])
        let extent = output.extent
        let width = Int(extent.width)
        let height = Int(extent.height)
        guard width > 0, height > 0 else { return 0 }

        var buffer = [UInt8](repeating: 0, count: width * height)
        context.render(output,
                       toBitmap: &buffer,
                       rowBytes: width,
                       bounds: extent,
                       format: .R8,
                       colorSpace: nil)

        let values = buffer.map { Double($0) }
        let mean = values.reduce(0, +) / Double(values.count)
        let variance = values.reduce(0) { $0 + pow($1 - mean, 2) } / Double(values.count)

        return min(1.0, max(0.0, variance / 2_000.0))
    }
}

@available(macOS 10.15, *)
private enum FaceQualityScorer {
    static func score(cgImage: CGImage) -> Double {
        let request = VNDetectFaceLandmarksRequest()
        let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
        do {
            try handler.perform([request])
        } catch {
            return 0
        }

        let observations = request.results ?? []
        guard !observations.isEmpty else { return 0.2 }

        let best = observations.max { lhs, rhs in
            (lhs.boundingBox.width * lhs.boundingBox.height) < (rhs.boundingBox.width * rhs.boundingBox.height)
        }

        guard let landmarks = best?.landmarks else { return 0.3 }

        var present = 0
        var total = 0

        func count(_ region: VNFaceLandmarkRegion2D?) {
            total += 1
            if region?.pointCount ?? 0 > 0 { present += 1 }
        }

        count(landmarks.leftEye)
        count(landmarks.rightEye)
        count(landmarks.nose)
        count(landmarks.outerLips)

        return Double(present) / Double(max(1, total))
    }
}
