import Foundation
import Testing
@testable import ArchiveCore

/// 包内编辑能力矩阵：7zz 能创建的容器（ZIP 家族 / 7Z / TAR 系）可写回；
/// RAR、磁盘映像、单文件压缩体只读；未解锁加密包与分卷包同样不进编辑态。
struct EditPolicyTests {

    private func url(_ name: String) -> URL {
        URL(fileURLWithPath: "/tmp/\(name)")
    }

    @Test("ZIP 与 JAR 可编辑")
    func zipFamilyIsEditable() {
        #expect(ArchiveEditPolicy.capability(
            url: url("a.zip"), format: .zip, isEncrypted: false
        ) == .editable)
        #expect(ArchiveEditPolicy.capability(
            url: url("app.jar"), format: .zip, isEncrypted: false
        ) == .editable)
        #expect(ArchiveEditPolicy.capability(
            url: url("pkg.apk"), format: .zip, isEncrypted: false
        ) == .editable)
    }

    @Test("7Z 与 TAR 系同样可写回")
    func sevenZipAndTarFamilyAreEditable() {
        for (name, format) in [
            ("a.7z", ArchiveFormat.sevenZip),
            ("a.tar", ArchiveFormat.tar),
            ("a.tgz", ArchiveFormat.tgz),
            ("a.tar.gz", ArchiveFormat.tgz),
            ("a.tbz2", ArchiveFormat.tbz2),
            ("a.txz", ArchiveFormat.txz),
            ("a.tzst", ArchiveFormat.tzst),
        ] {
            #expect(ArchiveEditPolicy.capability(
                url: url(name), format: format, isEncrypted: false
            ) == .editable, "\(name) 应可编辑")
        }
    }

    @Test("不可写回的格式为只读")
    func nonWritableFormatsAreReadOnly() {
        for (name, format) in [
            ("a.rar", ArchiveFormat.rar),
            ("a.dmg", ArchiveFormat.dmg),
            ("a.cab", ArchiveFormat("CAB")),
            ("a.gz", ArchiveFormat.tar),
        ] {
            guard case .readOnly(let reason) = ArchiveEditPolicy.capability(
                url: url(name), format: format, isEncrypted: false
            ) else {
                Issue.record("\(name) 不应可编辑")
                continue
            }
            #expect(!reason.isEmpty)
        }
    }

    @Test("写回目标格式按扩展名判定")
    func rewritableFormatUsesExtension() {
        #expect(ArchiveEditPolicy.rewritableFormat(for: url("a.tar.gz")) == .tgz)
        #expect(ArchiveEditPolicy.rewritableFormat(for: url("a.tbz2")) == .tbz2)
        #expect(ArchiveEditPolicy.rewritableFormat(for: url("a.rar")) == nil)
    }

    @Test("加密包与分卷包为只读")
    func encryptedAndVolumeAreReadOnly() {
        guard case .readOnly(let encrypted) = ArchiveEditPolicy.capability(
            url: url("secret.zip"), format: .zip, isEncrypted: true
        ) else {
            Issue.record("加密包不应可编辑")
            return
        }
        #expect(encrypted.contains("加密"))

        guard case .readOnly(let volume) = ArchiveEditPolicy.capability(
            url: url("big.zip.001"), format: .zip, isEncrypted: false
        ) else {
            Issue.record("分卷包不应可编辑")
            return
        }
        #expect(volume.contains("分卷"))
    }

    @Test("同时保留的命名规则")
    func keepBothNaming() {
        #expect(ArchiveEntryName.keepBoth("报告.pdf", taken: ["报告.pdf"]) == "报告 2.pdf")
        #expect(ArchiveEntryName.keepBoth("报告.pdf", taken: ["报告.pdf", "报告 2.pdf"]) == "报告 3.pdf")
        #expect(ArchiveEntryName.keepBoth("README", taken: ["README"]) == "README 2")
        #expect(ArchiveEntryName.keepBoth("a.tar.gz", taken: ["a.tar.gz"]) == "a.tar 2.gz")
    }

    @Test("JAR 签名文件识别")
    func packageSignatureDetection() {
        #expect(!ArchiveEditPolicy.containsPackageSignature(paths: [
            "META-INF/MANIFEST.MF", "com/example/Main.class"
        ]))
        #expect(ArchiveEditPolicy.containsPackageSignature(paths: [
            "META-INF/MANIFEST.MF", "META-INF/CERT.SF"
        ]))
        #expect(ArchiveEditPolicy.containsPackageSignature(paths: ["META-INF/CERT.RSA"]))
        #expect(ArchiveEditPolicy.containsPackageSignature(paths: ["META-INF/KEY.DSA"]))
        // 只在 META-INF 根下才算签名；子目录里的同名扩展名不算
        #expect(!ArchiveEditPolicy.containsPackageSignature(paths: ["docs/META-INF/CERT.SF"]))
    }
}
