import Foundation
import Testing
@testable import AfterwordCore

@Suite("Cohere Metal 4 Q8/Q4 layout: fail-closed naming, 0a2d1c2 re-key, locked atomic upgrade")
struct CohereQ8UpgradeSafetyTests {
    private typealias Converter = CohereMetalModelConverter

    private static func scratch(_ label: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("afterword-q8safety-\(label)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private static func readIndex(_ dir: URL) throws -> CohereMetalIndex {
        try JSONDecoder().decode(CohereMetalIndex.self, from: Data(contentsOf: dir.appendingPathComponent("index.json")))
    }

    private static func tensorBytes(_ dir: URL, _ entry: CohereMetalIndex.TensorEntry) throws -> Data {
        let weights = try Data(contentsOf: dir.appendingPathComponent("weights.bin"), options: .alwaysMapped)
        let count = try #require(Converter.byteCount(for: entry))
        return weights.subdata(in: entry.offset..<(entry.offset + count))
    }

    private static func snapshot(_ dir: URL) throws -> [String: Data] {
        var files: [String: Data] = [:]
        for name in try FileManager.default.contentsOfDirectory(atPath: dir.path) {
            files[name] = try Data(contentsOf: dir.appendingPathComponent(name))
        }
        return files
    }

    private static func leftoverStaging(in parent: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: parent.path)
            .filter { $0.hasPrefix(".staging-") || $0.contains(".q8upgrade-") }
    }

    /// A `0a2d1c2`-style folder: the upgraded bytes with INT8 / 4-bit tensors (and scales) under their plain names.
    private static func makeLegacyFolder(from upgradedDir: URL, to legacyDir: URL) throws {
        try FileManager.default.copyItem(at: upgradedDir, to: legacyDir)
        let index = try readIndex(legacyDir)
        var tensors: [String: CohereMetalIndex.TensorEntry] = [:]
        for (name, entry) in index.tensors {
            var legacyName = name
            for suffix in [Converter.int8Suffix, Converter.q4Suffix] {
                if legacyName.hasSuffix(suffix) {
                    legacyName = String(legacyName.dropLast(suffix.count))
                } else if legacyName.hasSuffix(suffix + Converter.scaleSuffix) {
                    legacyName = String(legacyName.dropLast((suffix + Converter.scaleSuffix).count)) + Converter.scaleSuffix
                }
            }
            tensors[legacyName] = entry
        }
        let legacy = CohereMetalIndex(format_version: index.format_version, config: index.config, tensors: tensors)
        try JSONEncoder().encode(legacy).write(to: legacyDir.appendingPathComponent("index.json"))
    }

    @Test("Fresh Q8/Q4 export and FP16 upgrade share one layout, and no linear keeps its plain name (older builds fail closed)")
    func freshAndUpgradedLayoutsFailClosed() throws {
        let tmp = try Self.scratch("layout")
        defer { try? FileManager.default.removeItem(at: tmp) }
        let fresh = try CohereMiniSnapshot.convert(into: tmp.appendingPathComponent("fresh"), scratch: tmp, quantization: .q8q4)
        let fp16Dir = tmp.appendingPathComponent("fp16")
        let fp16 = try CohereMiniSnapshot.convert(into: fp16Dir, scratch: tmp, quantization: .fp16)
        #expect(Converter.weightLayout(fp16) == .fp16)
        #expect(Converter.weightLayout(fresh) == .q8q4)
        #expect(try Converter.upgradeInstalledDirectory(fp16Dir) == .quantized)
        let upgraded = try Self.readIndex(fp16Dir)
        #expect(Converter.weightLayout(upgraded) == .q8q4)

        #expect(Set(fresh.tensors.keys) == Set(upgraded.tensors.keys))
        for (name, entry) in fresh.tensors {
            #expect(upgraded.tensors[name]?.dtype == entry.dtype, "\(name)")
            #expect(upgraded.tensors[name]?.shape == entry.shape, "\(name)")
        }

        for index in [fresh, upgraded] {
            // What a pre-Q8 or 0a2d1c2 build looks up: `index.tensors[<plain name>]`. It must find nothing for
            // any quantized linear (and no plain-named tensor may hold INT8 / 4-bit bytes), so it throws
            // "Missing tensor" rather than binding quantized bytes as FP16.
            for (name, _) in Converter.quantizableLinearNames(index) {
                #expect(index.tensors[name] == nil, "\(name) is still visible to older builds")
                let stored = try #require(Converter.storedTensor(name, in: index.tensors))
                #expect(stored.isQuantized)
                #expect(stored.name.hasSuffix(Converter.int8Suffix) || stored.name.hasSuffix(Converter.q4Suffix))
            }
            for (name, entry) in index.tensors where entry.dtype == "i8" || entry.dtype == "q4" {
                #expect(name.hasSuffix(Converter.int8Suffix) || name.hasSuffix(Converter.q4Suffix), "\(name)")
            }
            let weightsSize = index == fresh
                ? try FileManager.default.attributesOfItem(atPath: tmp.appendingPathComponent("fresh/weights.bin").path)[.size] as! Int
                : try FileManager.default.attributesOfItem(atPath: fp16Dir.appendingPathComponent("weights.bin").path)[.size] as! Int
            #expect(Converter.validationFailure(index, weightsByteCount: weightsSize) == nil)
        }
        #expect(fresh.tensors["dec.embed"]?.dtype == "f16")
    }

    @Test("Upgrade keeps every non-linear tensor and the vocab files byte-identical")
    func passthroughTensorsAreByteIdentical() throws {
        let tmp = try Self.scratch("passthrough")
        defer { try? FileManager.default.removeItem(at: tmp) }
        let dir = tmp.appendingPathComponent("model")
        let fp16 = try CohereMiniSnapshot.convert(into: dir, scratch: tmp, quantization: .fp16)
        let before = try Self.snapshot(dir)
        var beforeTensors: [String: Data] = [:]
        for (name, entry) in fp16.tensors { beforeTensors[name] = try Self.tensorBytes(dir, entry) }

        #expect(try Converter.upgradeInstalledDirectory(dir) == .quantized)
        let upgraded = try Self.readIndex(dir)
        let linearNames = Set(Converter.quantizableLinearNames(fp16).map(\.name))
        var checked = 0
        for (name, bytes) in beforeTensors where !linearNames.contains(name) {
            let entry = try #require(upgraded.tensors[name], "\(name) vanished")
            #expect(entry.dtype == fp16.tensors[name]?.dtype)
            #expect(entry.shape == fp16.tensors[name]?.shape)
            #expect(try Self.tensorBytes(dir, entry) == bytes, "\(name) changed")
            checked += 1
        }
        // Subsampler, cross-KV, embedding, every alignment head tensor, norms, mel tables...
        #expect(checked == fp16.tensors.count - linearNames.count + 1) // + 1: `dec.head.w` is new, not a pass-through
        for name in ["sub.out.w", "dec.0.cross.kv.w", "dec.embed", "align.ctc.w", "align.bnd.0.conv.w", "mel.filters"] {
            #expect(upgraded.tensors[name] != nil, "\(name)")
        }
        let after = try Self.snapshot(dir)
        #expect(after["vocab.json"] == before["vocab.json"])
        #expect(after["ctc_vocab.json"] == before["ctc_vocab.json"])
        #expect(try Self.leftoverStaging(in: tmp).isEmpty)
    }

    @Test("A 0a2d1c2 folder (unsuffixed i8/q4) is re-keyed in index.json only; weights.bin is untouched")
    func legacyFolderIsRekeyedWithoutRewritingWeights() throws {
        let tmp = try Self.scratch("rekey")
        defer { try? FileManager.default.removeItem(at: tmp) }
        let upgradedDir = tmp.appendingPathComponent("upgraded")
        try CohereMiniSnapshot.convert(into: upgradedDir, scratch: tmp, quantization: .fp16)
        try Converter.upgradeInstalledDirectory(upgradedDir)
        let legacyDir = tmp.appendingPathComponent("legacy")
        try Self.makeLegacyFolder(from: upgradedDir, to: legacyDir)

        let legacy = try Self.readIndex(legacyDir)
        #expect(Converter.weightLayout(legacy) == .legacyUnsuffixedQ8Q4)
        #expect(legacy.tensors["enc.0.ff1.gu.w"]?.dtype == "i8")
        #expect(legacy.tensors["enc.0.ff1.gu.w.s"]?.dtype == "f32")
        // The engine still resolves the legacy layout (with `<name>.s` scales) without migrating it.
        let resolved = try #require(Converter.storedTensor("enc.0.ff1.gu.w", in: legacy.tensors))
        #expect(resolved.name == "enc.0.ff1.gu.w" && resolved.scaleName == "enc.0.ff1.gu.w.s")

        let weightsURL = legacyDir.appendingPathComponent("weights.bin")
        let weightsBefore = try Data(contentsOf: weightsURL)
        let inodeBefore = try FileManager.default.attributesOfItem(atPath: weightsURL.path)[.systemFileNumber] as? Int

        let start = ContinuousClock.now
        #expect(try Converter.upgradeInstalledDirectory(legacyDir) == .rekeyed)
        #expect(ContinuousClock.now - start < .seconds(1))

        let rekeyed = try Self.readIndex(legacyDir)
        #expect(rekeyed.tensors == (try Self.readIndex(upgradedDir)).tensors)
        #expect(Converter.weightLayout(rekeyed) == .q8q4)
        #expect(try Data(contentsOf: weightsURL) == weightsBefore)
        #expect(try FileManager.default.attributesOfItem(atPath: weightsURL.path)[.systemFileNumber] as? Int == inodeBefore)
        #expect(try Converter.upgradeInstalledDirectory(legacyDir) == .alreadyQuantized)
        #expect(try FileManager.default.contentsOfDirectory(atPath: legacyDir.path).sorted()
            == ["ctc_vocab.json", "index.json", "vocab.json", "weights.bin"])
    }

    @Test("Validation rejects out-of-bounds tensors and quantized tensors without matching scales")
    func validationCatchesMismatchedPairs() throws {
        let tmp = try Self.scratch("validate")
        defer { try? FileManager.default.removeItem(at: tmp) }
        let index = try CohereMiniSnapshot.convert(into: tmp.appendingPathComponent("m"), scratch: tmp, quantization: .q8q4)
        let size = try FileManager.default.attributesOfItem(atPath: tmp.appendingPathComponent("m/weights.bin").path)[.size] as! Int
        #expect(Converter.validationFailure(index, weightsByteCount: size) == nil)
        // An FP16 index paired with a smaller Q8/Q4 weights.bin (a mixed pair mid-swap) is caught.
        #expect(Converter.validationFailure(index, weightsByteCount: size / 2) != nil)

        func without(_ name: String) -> CohereMetalIndex {
            var tensors = index.tensors
            tensors[name] = nil
            return CohereMetalIndex(format_version: index.format_version, config: index.config, tensors: tensors)
        }
        #expect(Converter.validationFailure(without("enc.0.attn.o.w.i8.s"), weightsByteCount: size)?.contains("enc.0.attn.o.w.i8") == true)
        #expect(Converter.validationFailure(without("dec.head.w.q4.s"), weightsByteCount: size)?.contains("dec.head.w.q4") == true)

        var wrongDType = index.tensors
        let scale = try #require(wrongDType["dec.0.mlp.gu.w.q4.s"])
        wrongDType["dec.0.mlp.gu.w.q4.s"] = CohereMetalIndex.TensorEntry(offset: scale.offset, shape: scale.shape, dtype: "f32")
        let bad = CohereMetalIndex(format_version: index.format_version, config: index.config, tensors: wrongDType)
        #expect(Converter.validationFailure(bad, weightsByteCount: size) != nil)
        #expect(Converter.weightLayout(without("enc.0.attn.o.w.i8")) == .mixed)
    }

    @Test("Concurrent upgrades of one folder serialize on the flock: one quantizes, the rest see it done or busy")
    func concurrentUpgradesSerialize() throws {
        let tmp = try Self.scratch("concurrent")
        defer { try? FileManager.default.removeItem(at: tmp) }
        let dir = tmp.appendingPathComponent("model")
        try CohereMiniSnapshot.convert(into: dir, scratch: tmp, quantization: .fp16)

        let outcomes = OSAllocatedUnfairLockBox<[String]>([])
        DispatchQueue.concurrentPerform(iterations: 6) { i in
            let mode: Converter.UpgradeLockMode = i.isMultiple(of: 2) ? .wait : .skipIfBusy
            let result: String
            do {
                result = try Converter.upgradeInstalledDirectory(dir, lockMode: mode).rawValue
            } catch {
                result = "error: \(error)"
            }
            outcomes.mutate { $0.append(result) }
        }
        let all = outcomes.value
        #expect(all.filter { $0 == "quantized" }.count == 1, "\(all)")
        #expect(all.allSatisfy { ["quantized", "alreadyQuantized", "busy"].contains($0) }, "\(all)")
        #expect(Converter.weightLayout(try Self.readIndex(dir)) == .q8q4)
        #expect(try Self.leftoverStaging(in: tmp).isEmpty)

        // While another process holds the lock, a background (`.skipIfBusy`) upgrade backs off untouched.
        let dir2 = tmp.appendingPathComponent("model2")
        try CohereMiniSnapshot.convert(into: dir2, scratch: tmp, quantization: .fp16)
        let fd = open(Converter.upgradeLockURL(for: dir2).path, O_CREAT | O_RDWR, 0o644)
        #expect(fd >= 0)
        #expect(flock(fd, LOCK_EX) == 0)
        let before = try Self.snapshot(dir2)
        #expect(try Converter.upgradeInstalledDirectory(dir2, lockMode: .skipIfBusy) == .busy)
        #expect(try Self.snapshot(dir2) == before)
        close(fd)
        #expect(try Converter.upgradeInstalledDirectory(dir2, lockMode: .skipIfBusy) == .quantized)
    }

    @Test("A folder deleted mid-upgrade is not resurrected, and staging is cleaned up")
    func deletedDuringUpgradeIsNotResurrected() throws {
        let tmp = try Self.scratch("deleted")
        defer { try? FileManager.default.removeItem(at: tmp) }
        let dir = tmp.appendingPathComponent("model")
        try CohereMiniSnapshot.convert(into: dir, scratch: tmp, quantization: .fp16)
        #expect(throws: Converter.UpgradeError.self) {
            try Converter.upgradeInstalledDirectory(dir, stagingDirectory: nil, lockMode: .wait) {
                try FileManager.default.removeItem(at: dir)
            }
        }
        #expect(!FileManager.default.fileExists(atPath: dir.path))
        #expect(try Self.leftoverStaging(in: tmp).isEmpty)
    }

    @Test("A folder re-downloaded mid-upgrade keeps the new download; the stale upgrade is discarded")
    func replacedDuringUpgradeKeepsReplacement() throws {
        let tmp = try Self.scratch("replaced")
        defer { try? FileManager.default.removeItem(at: tmp) }
        let dir = tmp.appendingPathComponent("model")
        try CohereMiniSnapshot.convert(into: dir, scratch: tmp, quantization: .fp16)
        let replacement = tmp.appendingPathComponent("replacement")
        try CohereMiniSnapshot.convert(into: replacement, scratch: tmp, quantization: .fp16)
        let replacementFiles = try Self.snapshot(replacement)
        #expect(throws: Converter.UpgradeError.self) {
            try Converter.upgradeInstalledDirectory(dir, stagingDirectory: nil, lockMode: .wait) {
                _ = try FileManager.default.replaceItemAt(dir, withItemAt: replacement)
            }
        }
        #expect(try Self.snapshot(dir) == replacementFiles)
        #expect(Converter.weightLayout(try Self.readIndex(dir)) == .fp16)
        #expect(try Self.leftoverStaging(in: tmp).isEmpty)
    }

    @Test("An interrupted upgrade leaves the FP16 folder byte-identical; crash leftovers are sweepable")
    func interruptedUpgradeLeavesOriginal() throws {
        struct Interrupted: Error {}
        let tmp = try Self.scratch("interrupted")
        defer { try? FileManager.default.removeItem(at: tmp) }
        let dir = tmp.appendingPathComponent("model")
        try CohereMiniSnapshot.convert(into: dir, scratch: tmp, quantization: .fp16)
        let before = try Self.snapshot(dir)
        let staging = tmp.appendingPathComponent(Converter.stagingName(folderName: "model"), isDirectory: true)
        #expect(throws: Interrupted.self) {
            try Converter.upgradeInstalledDirectory(dir, stagingDirectory: staging, lockMode: .wait) {
                #expect(FileManager.default.fileExists(atPath: staging.appendingPathComponent("weights.bin").path))
                throw Interrupted()
            }
        }
        #expect(try Self.snapshot(dir) == before)
        #expect(try Self.leftoverStaging(in: tmp).isEmpty)

        // If the process dies instead, its `.staging-<folder>-p<pid>-<UUID>` is swept once that PID is gone.
        let name = Converter.stagingName(folderName: "cohere-2.0", pid: 4_242)
        #expect(Converter.owningPID(fromStagingName: name) == 4_242)
        let now = Date()
        #expect(Converter.isAbandonedStaging(name: name, modifiedAt: now, now: now, selfPID: 1, isActiveInThisProcess: false) { _ in false })
        #expect(!Converter.isAbandonedStaging(name: name, modifiedAt: now, now: now, selfPID: 1, isActiveInThisProcess: false) { _ in true })
        #expect(!Converter.isAbandonedStaging(name: name, modifiedAt: now, now: now, selfPID: 4_242, isActiveInThisProcess: true) { _ in true })
        // 0a2d1c2's PID-less `.<folder>.q8upgrade-<UUID>` leftovers go once untouched for an hour.
        let legacy = ".cohere-2.0.q8upgrade-\(UUID().uuidString)"
        #expect(Converter.isAbandonedStaging(name: legacy, modifiedAt: now.addingTimeInterval(-3_700), now: now, isActiveInThisProcess: false) { _ in true })
        #expect(!Converter.isAbandonedStaging(name: legacy, modifiedAt: now.addingTimeInterval(-60), now: now, isActiveInThisProcess: false) { _ in true })
        // The upgrade lock file and model folders are never swept.
        #expect(!Converter.isAbandonedStaging(name: ".cohere-2.0.q8q4.lock", modifiedAt: .distantPast, now: now, isActiveInThisProcess: false) { _ in false })
        #expect(!Converter.isAbandonedStaging(name: "cohere-2.0", modifiedAt: .distantPast, now: now, isActiveInThisProcess: false) { _ in false })
    }

    @Test("vImage and scalar FP16 → FP32 agree on all 65,536 bit patterns")
    func vImageMatchesScalarFP16Conversion() {
        let bits = (0...UInt16.max).map { $0.littleEndian }
        let (fast, scalar) = bits.withUnsafeBytes { raw in
            (Converter.float16ToFloat32(raw.baseAddress!, count: bits.count),
             Converter.float16ToFloat32Scalar(raw.baseAddress!, count: bits.count))
        }
        #expect(fast.count == 65_536 && scalar.count == 65_536)
        var mismatches = 0
        for i in 0..<bits.count {
            if fast[i].isNaN || scalar[i].isNaN {
                if fast[i].isNaN != scalar[i].isNaN { mismatches += 1 }
            } else if fast[i].bitPattern != scalar[i].bitPattern {
                mismatches += 1
            }
        }
        #expect(mismatches == 0)
    }

    @Test("INT8 and Q4 quantizers round exact halves to even, like Metal's rint")
    func quantizersRoundTiesToEven() throws {
        // INT8: max |v| = 127 gives scale 1, so v * (127 / maxAbs) == v and halves are exact ties.
        let row: [Float] = [127, 0.5, 1.5, 2.5, -0.5, -1.5, -2.5, 126.5]
        let (q, s) = Converter.quantizeInt8PerRow(row, rows: 1, cols: row.count)
        #expect(s == [1])
        #expect(q == [127, 0, 2, 2, 0, -2, -2, 126])

        // Q4: lo = 0, hi = 15 gives scale 1 and offset 0 exactly in FP16.
        var group = [Float](repeating: 0, count: 32)
        group[1] = 15
        let ties: [Float] = [0.5, 1.5, 2.5, 3.5, 4.5, 13.5, 14.5]
        for (k, v) in ties.enumerated() { group[16 + k] = v }
        let (packed, sm) = try Converter.quantizeQ4Group32(group, rows: 1, cols: 32)
        #expect(Converter.float16BitsToFloat(sm[0]) == 1)
        #expect(Converter.float16BitsToFloat(sm[1]) == 0)
        // Byte j: element j in the low nibble, element j + 16 in the high nibble.
        let high = (0..<ties.count).map { Int(packed[$0] >> 4) }
        #expect(high == [0, 2, 2, 4, 4, 14, 14])
        #expect(Int(packed[1] & 0x0F) == 15)
    }
}

/// Minimal lock-protected box for collecting results across `concurrentPerform` iterations in tests.
final class OSAllocatedUnfairLockBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value

    init(_ value: Value) { stored = value }

    var value: Value { lock.withLock { stored } }

    func mutate(_ body: (inout Value) -> Void) { lock.withLock { body(&stored) } }
}
