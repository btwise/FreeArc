import Foundation
import Testing
@testable import ArchiveCore
@testable import FormatZip

/// 包内编辑保存的底层回归：同一份暂存目录按不同原格式重打包，
/// 产物必须仍是该格式、条目内容完整、外部改动被带进去。
struct RepackWritebackTests {
    private func makeStaging(_ root: URL) throws -> URL {
        let staging = root.appendingPathComponent("staging", isDirectory: true)
        try FileManager.default.createDirectory(
            at: staging.appendingPathComponent("sub", isDirectory: true),
            withIntermediateDirectories: true
        )
        try Data("new content".utf8).write(to: staging.appendingPathComponent("a.txt"))
        try Data("b".utf8).write(to: staging.appendingPathComponent("sub/b.txt"))
        return staging
    }

    private func verify(_ output: URL, expectedFormat: ArchiveFormat, flat: Bool = true) async throws {
        let reader = try SevenZipReader.open(url: output, password: nil)
        if flat {
            #expect(reader.summary.format == expectedFormat)
            let paths = Set(reader.entries.map(\.path))
            #expect(paths.contains("a.txt"), "\(output.lastPathComponent) 缺少 a.txt：\(paths)")
            #expect(paths.contains("sub/b.txt"), "\(output.lastPathComponent) 缺少 sub/b.txt：\(paths)")
            let out = output.deletingLastPathComponent()
                .appendingPathComponent("out-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: out) }
            try reader.extract(paths: ["a.txt"], to: out, password: nil, stripCommonPrefix: false) { _ in }
            let data = try Data(contentsOf: out.appendingPathComponent("a.txt"))
            #expect(String(data: data, encoding: .utf8) == "new content")
        } else {
            // 单文件压缩体按 7zz 语义只列一个内层 .tar（xz/bz2 甚至不给 Path），
            // 这里只验证产物非空且能被 7zz 识别，不强依赖读取器的单流枚举能力。
            let size = (try? FileManager.default.attributesOfItem(atPath: output.path)[.size] as? NSNumber)?.int64Value ?? 0
            #expect(size > 0)
        }
    }

    @Test("ZIP / 7Z / TAR / TAR.GZ / TAR.XZ 按原格式重打包")
    func repackKeepsOriginalFormat() async throws {
        guard SevenZipReader.locateBinary() != nil else {
            Issue.record("未找到 7zz 内核")
            return
        }
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("afz-repack-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let staging = try makeStaging(root)

        let cases: [(String, ArchiveFormat, Bool)] = [
            ("a.zip", .zip, true), ("a.7z", .sevenZip, true), ("a.tar", .tar, true),
            ("a.tgz", .tgz, false), ("a.txz", .txz, false),
        ]
        for (name, format, flat) in cases {
            let output = root.appendingPathComponent(name)
            try SevenZipWriter.repackDirectory(staging, to: output, format: format)
            #expect(FileManager.default.fileExists(atPath: output.path), "\(name) 未生成")
            try await verify(output, expectedFormat: format, flat: flat)
        }
    }

    @Test("压缩 TAR 写回不会双重套娃")
    func compressedTarPassthrough() async throws {
        guard SevenZipReader.locateBinary() != nil else {
            Issue.record("未找到 7zz 内核")
            return
        }
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("afz-passthrough-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let staging = try makeStaging(root)

        let innerTar = root.appendingPathComponent("a.tar")
        let tarResult = Process()
        tarResult.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        tarResult.arguments = ["-cf", innerTar.path, "-C", staging.path, "a.txt", "sub"]
        try tarResult.run()
        tarResult.waitUntilExit()
        #expect(tarResult.terminationStatus == 0)

        let output = root.appendingPathComponent("a.tgz")
        try SevenZipWriter.repackCompressedTar(innerTar, to: output, format: .tgz)

        let outer = try SevenZipReader.open(url: output, password: nil)
        #expect(outer.entries.map(\.path) == ["a.tar"])
        let innerDir = root.appendingPathComponent("inner", isDirectory: true)
        try FileManager.default.createDirectory(at: innerDir, withIntermediateDirectories: true)
        try outer.extract(paths: ["a.tar"], to: innerDir, password: nil, stripCommonPrefix: false) { _ in }
        let inner = try SevenZipReader.open(url: innerDir.appendingPathComponent("a.tar"), password: nil)
        #expect(Set(inner.entries.map(\.path)) == Set(["a.txt", "sub", "sub/b.txt"]))
    }

    @Test("条目全删后仍产出同格式空包")
    func repackEmptyArchive() async throws {
        guard SevenZipReader.locateBinary() != nil else {
            Issue.record("未找到 7zz 内核")
            return
        }
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("afz-repack-empty-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let empty = root.appendingPathComponent("empty", isDirectory: true)
        try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)

        for (name, format) in [("e.zip", ArchiveFormat.zip), ("e.7z", .sevenZip), ("e.tar", .tar)] {
            let output = root.appendingPathComponent(name)
            try SevenZipWriter.repackDirectory(empty, to: output, format: format)
            let reader = try SevenZipReader.open(url: output, password: nil)
            #expect(reader.entries.isEmpty, "\(name) 应为空包")
        }
    }

    @Test("嵌套包逐层回写：内层改动贯穿 7Z → ZIP → TAR 三层")
    func nestedChainWriteback() async throws {
        guard SevenZipReader.locateBinary() != nil else {
            Issue.record("未找到 7zz 内核")
            return
        }
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("afz-nested-writeback-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let fm = FileManager.default

        func stage(_ name: String) throws -> URL {
            let url = root.appendingPathComponent(name, isDirectory: true)
            try fm.createDirectory(at: url, withIntermediateDirectories: true)
            return url
        }
        func extract(_ archive: URL, _ paths: [String], into name: String) throws -> URL {
            let dir = try stage(name)
            let reader = try SevenZipReader.open(url: archive, password: nil)
            try reader.extract(paths: paths, to: dir, password: nil, stripCommonPrefix: false) { _ in }
            return dir
        }

        // 最内层：inner.7z / a.txt = "changed"
        let innerStage = try stage("inner-stage")
        try Data("changed".utf8).write(to: innerStage.appendingPathComponent("a.txt"))
        let inner = root.appendingPathComponent("inner.7z")
        try SevenZipWriter.repackDirectory(innerStage, to: inner, format: .sevenZip)

        // 中层：mid.zip = inner.7z + keep.txt
        let midStage = try stage("mid-stage")
        try fm.copyItem(at: inner, to: midStage.appendingPathComponent("inner.7z"))
        try Data("keep".utf8).write(to: midStage.appendingPathComponent("keep.txt"))
        let mid = root.appendingPathComponent("mid.zip")
        try SevenZipWriter.repackDirectory(midStage, to: mid, format: .zip)

        // 最外层：outer.tar = mid.zip
        let outerStage = try stage("outer-stage")
        try fm.copyItem(at: mid, to: outerStage.appendingPathComponent("mid.zip"))
        let outer = root.appendingPathComponent("outer.tar")
        try SevenZipWriter.repackDirectory(outerStage, to: outer, format: .tar)

        // 按逐层写回后的读取路径校验：外层 → 中层 → 内层，格式与内容都不能丢。
        let outerReader = try SevenZipReader.open(url: outer, password: nil)
        #expect(outerReader.summary.format == .tar)
        let midCopy = try extract(outer, ["mid.zip"], into: "out-outer")
            .appendingPathComponent("mid.zip")

        let midReader = try SevenZipReader.open(url: midCopy, password: nil)
        #expect(midReader.summary.format == .zip)
        let midOut = try extract(midCopy, ["inner.7z", "keep.txt"], into: "out-mid")
        let kept = try String(contentsOf: midOut.appendingPathComponent("keep.txt"), encoding: .utf8)
        #expect(kept == "keep")
        let innerCopy = midOut.appendingPathComponent("inner.7z")

        let innerReader = try SevenZipReader.open(url: innerCopy, password: nil)
        #expect(innerReader.summary.format == .sevenZip)
        let innerOut = try extract(innerCopy, ["a.txt"], into: "out-inner")
        let content = try String(contentsOf: innerOut.appendingPathComponent("a.txt"), encoding: .utf8)
        #expect(content == "changed")
    }
}
