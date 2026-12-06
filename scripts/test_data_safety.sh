#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$( cd "$( dirname "${BASH_SOURCE[0]}" )" && pwd )"
PROJECT_ROOT="$( cd "$SCRIPT_DIR/.." && pwd )"
WORK_DIR="/tmp/Waytrace16_data_safety_$(date +%s)"
mkdir -p "$WORK_DIR"
trap 'rm -rf "$WORK_DIR"' EXIT

echo "=========================================="
echo "🧪 开始运行漫迹16 核心数据层脏数据压力自检..."
echo "=========================================="

cat > "$WORK_DIR/main.swift" <<'SWIFT_EOF'
import Foundation
import SQLite3

var passed = 0
var failed = 0

func expect(_ condition: Bool, _ name: String, detail: String = "") {
    if condition {
        passed += 1
        print("  [PASS] \(name)")
    } else {
        failed += 1
        print("  [FAIL] \(name)\(detail.isEmpty ? "" : " — \(detail)")")
    }
}

// MARK: - 1. SQLite Backup Integrity Validator (mirrors DataStore.validateSQLiteBackup)

func queryTableCount(db: OpaquePointer, table: String) -> Int? {
    var stmt: OpaquePointer?
    guard sqlite3_prepare_v2(db, "SELECT COUNT(*) FROM \(table);", -1, &stmt, nil) == SQLITE_OK else { return nil }
    defer { sqlite3_finalize(stmt) }
    guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
    return Int(sqlite3_column_int64(stmt, 0))
}

func validateSQLiteBackup(at tempURL: URL) -> String? {
    var testDB: OpaquePointer?
    let openRC = sqlite3_open_v2(tempURL.path, &testDB, SQLITE_OPEN_READWRITE, nil)
    guard openRC == SQLITE_OK, let testDB else {
        if let testDB { sqlite3_close(testDB) }
        return "无法打开 SQLite 数据库"
    }
    defer { sqlite3_close(testDB) }
    sqlite3_exec(testDB, "PRAGMA journal_mode=DELETE;", nil, nil, nil)

    var qcStmt: OpaquePointer?
    guard sqlite3_prepare_v2(testDB, "PRAGMA quick_check;", -1, &qcStmt, nil) == SQLITE_OK else {
        sqlite3_finalize(qcStmt)
        return "无法执行 PRAGMA quick_check"
    }
    var qcRows: [String] = []
    while sqlite3_step(qcStmt) == SQLITE_ROW {
        if let cStr = sqlite3_column_text(qcStmt, 0) {
            qcRows.append(String(cString: cStr))
        }
    }
    sqlite3_finalize(qcStmt)
    guard !qcRows.isEmpty, qcRows.allSatisfy({ $0.lowercased() == "ok" }) else {
        return "PRAGMA quick_check 失败"
    }

    var tableNames = Set<String>()
    var tblStmt: OpaquePointer?
    if sqlite3_prepare_v2(
        testDB,
        "SELECT name FROM sqlite_master WHERE type='table' AND name IN ('track_chunks','stays');",
        -1, &tblStmt, nil
    ) == SQLITE_OK {
        while sqlite3_step(tblStmt) == SQLITE_ROW {
            if let cStr = sqlite3_column_text(tblStmt, 0) {
                tableNames.insert(String(cString: cStr))
            }
        }
    }
    sqlite3_finalize(tblStmt)
    guard tableNames.contains("track_chunks") && tableNames.contains("stays") else {
        return "缺少核心表 track_chunks 或 stays"
    }
    guard queryTableCount(db: testDB, table: "track_chunks") != nil,
          queryTableCount(db: testDB, table: "stays") != nil else {
        return "核心表不可读"
    }
    return nil
}

// MARK: - 2. Dirty GPX / CSV / Rond Parsers (mirroring production guards)

struct CleanPoint {
    let lat: Double
    let lon: Double
    let ts: Double
}

func isValidCoord(_ lat: Double, _ lon: Double) -> Bool {
    lat.isFinite && lon.isFinite && abs(lat) <= 90 && abs(lon) <= 180 && (lat != 0 || lon != 0)
}

final class TestGPXDelegate: NSObject, XMLParserDelegate {
    var points: [CleanPoint] = []
    private var inPt = false
    private var lat: Double = .nan
    private var lon: Double = .nan
    private var ts: Double = 0
    private var buf = ""

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        buf = ""
        if elementName == "trkpt" {
            inPt = true
            lat = Double(attributeDict["lat"] ?? "") ?? .nan
            lon = Double(attributeDict["lon"] ?? "") ?? .nan
            ts = 1_700_000_000
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if inPt { buf += string }
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        if elementName == "time", inPt {
            let trimmed = buf.trimmingCharacters(in: .whitespacesAndNewlines)
            if let d = ISO8601DateFormatter().date(from: trimmed) {
                ts = d.timeIntervalSince1970
            }
        } else if elementName == "trkpt", inPt {
            inPt = false
            guard isValidCoord(lat, lon) else { return }
            points.append(CleanPoint(lat: lat, lon: lon, ts: ts))
        }
    }
}

func parseDirtyCSV(_ text: String) -> [CleanPoint] {
    var out: [CleanPoint] = []
    let lines = text.components(separatedBy: .newlines).dropFirst()
    for line in lines {
        let cols = line.split(separator: ",", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard cols.count >= 3,
              let ts = Double(cols[0]), ts.isFinite, ts > 0,
              let lat = Double(cols[1]),
              let lon = Double(cols[2]),
              isValidCoord(lat, lon) else { continue }
        out.append(CleanPoint(lat: lat, lon: lon, ts: ts))
    }
    return out
}

func sanitizeRondStay(arrival: Double, departure: Double?, lat: Double, lon: Double) -> (arr: Double, dep: Double, lat: Double, lon: Double)? {
    guard arrival.isFinite, isValidCoord(lat, lon) else { return nil }
    let dep: Double
    if let d = departure, d.isFinite, d >= arrival {
        dep = d
    } else {
        dep = arrival + 300
    }
    return (arrival, dep, lat, lon)
}

// MARK: - Execute Tests

let fm = FileManager.default
let tmp = fm.temporaryDirectory.appendingPathComponent("wt16-safety-\(UUID().uuidString)", isDirectory: true)
try! fm.createDirectory(at: tmp, withIntermediateDirectories: true)
defer { try? fm.removeItem(at: tmp) }

print("1) SQLite 损坏/伪造备份防御测试")
let emptyFile = tmp.appendingPathComponent("empty.sqlite")
fm.createFile(atPath: emptyFile.path, contents: Data())
expect(validateSQLiteBackup(at: emptyFile) != nil, "0 字节空文件必须被安全拒绝")

let textFile = tmp.appendingPathComponent("fake.sqlite")
try! "hello this is not a sqlite database".data(using: .utf8)!.write(to: textFile)
expect(validateSQLiteBackup(at: textFile) != nil, "非 SQLite 文本文件必须被安全拒绝")

let validDBURL = tmp.appendingPathComponent("valid.sqlite")
do {
    var db: OpaquePointer?
    sqlite3_open(validDBURL.path, &db)
    sqlite3_exec(db, "CREATE TABLE track_chunks (id TEXT PRIMARY KEY, start_date REAL, end_date REAL);", nil, nil, nil)
    sqlite3_exec(db, "CREATE TABLE stays (id TEXT PRIMARY KEY, arrival REAL, departure REAL, lat REAL, lon REAL);", nil, nil, nil)
    sqlite3_exec(db, "CREATE TABLE trips (id TEXT PRIMARY KEY, title TEXT);", nil, nil, nil)
    for i in 0..<20 {
        sqlite3_exec(db, "INSERT INTO stays VALUES ('id-\(i)', \(1700000000 + i * 600), \(1700000300 + i * 600), 28.14, 120.29);", nil, nil, nil)
    }
    sqlite3_close(db)
}
expect(validateSQLiteBackup(at: validDBURL) == nil, "合法 Waytrace16 SQLite 应通过校验")

let truncatedURL = tmp.appendingPathComponent("truncated.sqlite")
let validData = try! Data(contentsOf: validDBURL)
let cutData = validData.prefix(max(100, validData.count / 3))
try! cutData.write(to: truncatedURL)
expect(validateSQLiteBackup(at: truncatedURL) != nil, "截断损坏的 .sqlite 文件必须被安全拒绝")

let corruptedURL = tmp.appendingPathComponent("corrupted.sqlite")
var corruptBytes = validData
if corruptBytes.count > 4200 {
    // 破坏第 2 页（stays 表 B-Tree 页）页头与单元指针区，模拟磁盘位翻转/写入中断损坏
    for idx in 4096..<4200 { corruptBytes[idx] = 0xFF }
}
try! corruptBytes.write(to: corruptedURL)
expect(validateSQLiteBackup(at: corruptedURL) != nil, "页内容损坏的 .sqlite 文件必须被 PRAGMA quick_check 拦截")

print("2) 脏数据 GPX / CSV / Rond 解析与坐标/时间戳边界测试")
let hugeGarbage = String(repeating: "乱码🔥@#¥%[]{}", count: 3000)
let dirtyGPX = """
<?xml version="1.0" encoding="UTF-8"?>
<gpx version="1.1"><trk><trkseg>
  <trkpt lat="NaN" lon="120.1"><time>2026-01-01T10:00:00Z</time></trkpt>
  <trkpt lat="30.2" lon="Infinity"><time>2026-01-01T10:01:00Z</time></trkpt>
  <trkpt lat="999.0" lon="120.2"><time>2026-01-01T10:02:00Z</time></trkpt>
  <trkpt lat="0" lon="0"><time>2026-01-01T10:03:00Z</time></trkpt>
  <trkpt lat="28.1401" lon="120.2901"><time>2026-01-01T10:10:00Z</time><desc><![CDATA[\(hugeGarbage)]]></desc></trkpt>
  <trkpt lat="28.1415" lon="120.2912"><time>2026-01-01T10:05:00Z</time></trkpt>
</trkseg></trk></gpx>
"""
let gpxDelegate = TestGPXDelegate()
let xmlParser = XMLParser(data: Data(dirtyGPX.utf8))
xmlParser.delegate = gpxDelegate
_ = xmlParser.parse()
expect(gpxDelegate.points.count == 2, "脏 GPX 仅保留 2 个合法有限坐标点", detail: "got \(gpxDelegate.points.count)")

let brokenXMLDelegate = TestGPXDelegate()
let brokenParser = XMLParser(data: Data("<gpx><trkpt lat=\"28.1\" lon=\"120.2\"><desc><<<broken".utf8))
brokenParser.delegate = brokenXMLDelegate
expect(brokenParser.parse() == false, "语法破损 XML 安全返回失败且不崩溃")
expect(gpxDelegate.points.allSatisfy { isValidCoord($0.lat, $0.lon) }, "GPX 输出绝不含 NaN/Infinity/越界坐标")

let dirtyCSV = """
timestamp,lat,lon,note
1700000100,NaN,120.2,bad1
1700000200,28.1,inf,bad2
1700000300,190.5,120.2,bad3
bad_ts,28.1,120.2,bad4
\(hugeGarbage)
1700000500,28.1405,120.2905,ok1
1700000400,28.1410,120.2910,ok2_inverted_ts
"""
let csvPts = parseDirtyCSV(dirtyCSV)
expect(csvPts.count == 2, "脏 CSV 过滤乱码/NaN/Inf 后仅保留 2 条合法记录", detail: "got \(csvPts.count)")
expect(csvPts.allSatisfy { isValidCoord($0.lat, $0.lon) }, "CSV 输出绝不含非法坐标")

expect(sanitizeRondStay(arrival: 1700000500, departure: 1700000100, lat: .nan, lon: 120.2) == nil, "Rond NaN 坐标被安全过滤")
expect(sanitizeRondStay(arrival: 1700000500, departure: 1700000100, lat: 28.1, lon: .infinity) == nil, "Rond Infinity 坐标被安全过滤")
let fixedRond = sanitizeRondStay(arrival: 1700000500, departure: 1700000100, lat: 28.14, lon: 120.29)
expect(fixedRond != nil && fixedRond!.dep >= fixedRond!.arr, "Rond 时间倒挂记录自动修正为 departure >= arrival")

print("3) 重复合并/导入 3 次幂等性与去重测试")
let mergeDBURL = tmp.appendingPathComponent("merge_idempotent.sqlite")
var mergeDB: OpaquePointer?
sqlite3_open(mergeDBURL.path, &mergeDB)
sqlite3_exec(mergeDB, "CREATE TABLE track_chunks (id TEXT PRIMARY KEY, start_date REAL, end_date REAL);", nil, nil, nil)
sqlite3_exec(mergeDB, "CREATE TABLE stays (id TEXT PRIMARY KEY, arrival REAL, departure REAL, lat REAL, lon REAL);", nil, nil, nil)
sqlite3_exec(mergeDB, "CREATE TABLE trips (id TEXT PRIMARY KEY, title TEXT);", nil, nil, nil)

func runMergeOnce(db: OpaquePointer) {
    let chunkIDs = ["c-1", "c-2", "c-3"]
    let stayIDs = ["s-1", "s-2", "s-3", "s-4"]
    let tripIDs = ["t-1"]
    sqlite3_exec(db, "BEGIN TRANSACTION;", nil, nil, nil)
    for id in chunkIDs {
        sqlite3_exec(db, "INSERT OR IGNORE INTO track_chunks VALUES ('\(id)', 1700000000, 1700000600);", nil, nil, nil)
    }
    for id in stayIDs {
        sqlite3_exec(db, "INSERT OR IGNORE INTO stays VALUES ('\(id)', 1700000000, 1700000600, 28.14, 120.29);", nil, nil, nil)
    }
    for id in tripIDs {
        sqlite3_exec(db, "INSERT OR IGNORE INTO trips VALUES ('\(id)', '测试旅程');", nil, nil, nil)
    }
    sqlite3_exec(db, "COMMIT;", nil, nil, nil)
}

var countsPerRun: [(Int, Int, Int)] = []
for _ in 1...3 {
    runMergeOnce(db: mergeDB!)
    let c = queryTableCount(db: mergeDB!, table: "track_chunks") ?? -1
    let s = queryTableCount(db: mergeDB!, table: "stays") ?? -1
    let t = queryTableCount(db: mergeDB!, table: "trips") ?? -1
    countsPerRun.append((c, s, t))
}
sqlite3_close(mergeDB)

expect(countsPerRun[0] == (3, 4, 1) && countsPerRun[1] == (3, 4, 1) && countsPerRun[2] == (3, 4, 1),
       "同一测试数据连续合并 3 次记录数保持严格幂等 (3, 4, 1)",
       detail: "got \(countsPerRun)")

print("==========================================")
if failed == 0 {
    print("✅ 脏数据压力自检全部通过（\(passed)/\(passed) 项）")
    exit(0)
} else {
    print("❌ 自检失败：通过 \(passed) 项，失败 \(failed) 项")
    exit(1)
}
SWIFT_EOF

SDK_MACOS="$(xcrun --sdk macosx --show-sdk-path 2>/dev/null || true)"
if [ -z "$SDK_MACOS" ]; then
    export DEVELOPER_DIR="/Applications/Xcode.app/Contents/Developer"
    SDK_MACOS="$(xcrun --sdk macosx --show-sdk-path)"
fi

xcrun --sdk macosx swiftc \
    -swift-version 5 \
    -lsqlite3 \
    "$WORK_DIR/main.swift" \
    -o "$WORK_DIR/data_safety_test"

"$WORK_DIR/data_safety_test"
