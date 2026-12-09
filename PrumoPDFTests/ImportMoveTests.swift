import CryptoKit
import PDFKit
import XCTest
@testable import PrumoPDF

/// Importar movendo (1.17.0): o original é apagado depois de a cópia ser conferida, como no Windows 1.22.0.
@MainActor
final class ImportMoveTests: XCTestCase {
    override func tearDown() {
        UserDefaults.standard.removeObject(forKey: AppSettings.importModeKey)
        super.tearDown()
    }

    private func outside(_ name: String, pages: Int = 1) throws -> URL {
        let dir = TestPDF.tempDir().appendingPathComponent("fora", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent(name)
        try XCTUnwrap(TestPDF.digital(pages: pages, prefix: "M").dataRepresentation()).write(to: url)
        return url
    }

    func testCopyKeepsAndMoveDeletesTheOriginal() throws {
        let library = Library(baseDirectory: TestPDF.tempDir())
        let a = try outside("Recibo.pdf")
        XCTAssertEqual(library.importFiles([a]).count, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: a.path))

        let b = try outside("Contrato.pdf", pages: 2)
        let original = try Data(contentsOf: b)
        let moved = library.importFiles([b], into: "", move: true)
        XCTAssertEqual(moved.count, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: b.path), "o original foi apagado")
        XCTAssertEqual(try Data(contentsOf: moved[0].url), original)
        XCTAssertTrue(library.importKept.isEmpty)

        // arquivo que já está na biblioteca: mover não apaga nem duplica
        XCTAssertTrue(library.importFiles([moved[0].fileURL], move: true).isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: moved[0].fileURL.path))
    }

    func testMoveIntoTheVault() async throws {
        let library = Library(baseDirectory: TestPDF.tempDir())
        let prepared = try await library.prepareVault(password: "frase longa de teste 2026")
        _ = try await library.migrateToVault(prepared.vault) { _, _, _ in }
        let src = try outside("Recibo.pdf")
        let original = try Data(contentsOf: src)
        let items = library.importFiles([src], move: true)
        XCTAssertEqual(items.count, 1)
        XCTAssertTrue(PrumoVault.isSealed(url: items[0].fileURL))
        XCTAssertFalse(FileManager.default.fileExists(atPath: src.path))
        XCTAssertEqual(try Data(contentsOf: items[0].url), original)
        XCTAssertEqual(library.vault?.meta(of: items[0].fileURL)?["name"] as? String, "Recibo.pdf")
    }

    func testAsksOnceAndRemembers() throws {
        UserDefaults.standard.removeObject(forKey: AppSettings.importModeKey)
        let library = Library(baseDirectory: TestPDF.tempDir())
        let flow = AppFlow()
        var asked = 0
        var result: [PDFItem] = []
        let a = try outside("A.pdf")
        flow.importPDFs([a], library: library, ask: { asked += 1; $0.resolve(nil) }) { result = $0 }
        XCTAssertEqual(asked, 1)
        XCTAssertTrue(result.isEmpty, "cancelou: nada importado")
        XCTAssertTrue(FileManager.default.fileExists(atPath: a.path))
        XCTAssertEqual(AppSettings.importMode, "")

        flow.importPDFs([a], library: library, ask: { asked += 1; $0.resolve(true) }) { result = $0 }
        XCTAssertEqual(asked, 2)
        XCTAssertEqual(result.count, 1)
        XCTAssertEqual(AppSettings.importMode, "move")
        XCTAssertFalse(FileManager.default.fileExists(atPath: a.path))

        let b = try outside("B.pdf")
        flow.importPDFs([b], library: library, ask: { _ in asked += 1 }) { result = $0 }
        XCTAssertEqual(asked, 2, "não pergunta de novo")
        XCTAssertEqual(result.count, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: b.path))
    }
}
