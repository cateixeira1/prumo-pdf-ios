import CryptoKit
import PDFKit
import XCTest
@testable import PrumoPDF

/// Cofre do Prumo (formato "Cofre Prumo v1", o mesmo do Windows).
@MainActor
final class VaultTests: XCTestCase {
    private func vectors() throws -> (dir: URL, info: [String: Any]) {
        let bundle = Bundle(for: VaultTests.self)
        let src = try XCTUnwrap(bundle.url(forResource: "CofreV1", withExtension: nil))
        let dir = TestPDF.tempDir().appendingPathComponent(".prumo", isDirectory: true)
        try FileManager.default.createDirectory(at: dir.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: src, to: dir)
        let info = try JSONSerialization.jsonObject(with: Data(contentsOf: dir.appendingPathComponent("vetores.json"))) as! [String: Any]
        return (dir, info)
    }

    private func sha(_ d: Data) -> String { SHA256.hash(data: d).map { String(format: "%02x", $0) }.joined() }

    func testOpensTheWindowsVectorsWithPasswordAndRecovery() throws {
        let (dir, info) = try vectors()
        let v = try PrumoVault.load(PrumoVault.keyfileURL(metaDir: dir))
        XCTAssertFalse(try v.unlock(password: "senha errada do cofre"))
        XCTAssertTrue(try v.unlock(password: info["password"] as! String))
        let (small, meta) = try v.open(Data(contentsOf: dir.appendingPathComponent("exemplo.prumo")))
        XCTAssertEqual(sha(small), info["exemplo_sha256"] as? String)
        XCTAssertNotNil(meta["name"])
        let big = try v.open(Data(contentsOf: dir.appendingPathComponent("grande.prumo"))).data
        XCTAssertEqual(big.count, info["grande_size"] as? Int)
        XCTAssertEqual(sha(big), info["grande_sha256"] as? String)

        let r = try PrumoVault.load(PrumoVault.keyfileURL(metaDir: dir))
        XCTAssertTrue(try r.unlock(recovery: (info["recovery"] as! String).lowercased().replacingOccurrences(of: "-", with: " ")))
        XCTAssertEqual(sha(try r.open(Data(contentsOf: dir.appendingPathComponent("exemplo.prumo"))).data),
                       info["exemplo_sha256"] as? String)
    }

    func testTamperedFileIsRefused() throws {
        let (dir, info) = try vectors()
        let v = try PrumoVault.load(PrumoVault.keyfileURL(metaDir: dir))
        XCTAssertTrue(try v.unlock(password: info["password"] as! String))
        var blob = try Data(contentsOf: dir.appendingPathComponent("exemplo.prumo"))
        blob[blob.count - 40] ^= 0x01
        XCTAssertThrowsError(try v.open(blob))
        XCTAssertThrowsError(try v.open(blob.prefix(blob.count - 16)))
    }

    func testPasswordRulesMatchWindows() {
        XCTAssertNotNil(VaultPassword.problem("curta"))
        XCTAssertNotNil(VaultPassword.problem("123456789012345"))
        XCTAssertNotNil(VaultPassword.problem("abababababab"))
        XCTAssertNotNil(VaultPassword.problem("xqzabcdefwkt9"))
        XCTAssertNil(VaultPassword.problem("minha frase de 2026"))
        XCTAssertNil(VaultPassword.problem(VaultPassword.generate()))
    }

    func testLibraryGoesIntoTheVaultAndBack() async throws {
        let base = TestPDF.tempDir()
        let library = Library(baseDirectory: base)
        let a = try await library.save(newDocument: TestPDF.digital(pages: 2, prefix: "A"), name: "Laudo", folder: "")
        _ = try await library.save(newDocument: TestPDF.digital(pages: 1, prefix: "B"), name: "Contrato", folder: "")
        library.setFavorite(a, true)
        let password = "frase longa de teste 2026"

        let prepared = try await library.prepareVault(password: password)
        XCTAssertEqual(prepared.recovery.count, 44)
        XCTAssertTrue(library.items.allSatisfy { $0.fileURL.pathExtension == "pdf" })    // nada mudou ainda
        let n = try await library.migrateToVault(prepared.vault) { _, _, _ in }
        XCTAssertEqual(n, 2)

        let docs = base.appendingPathComponent("Documents")
        let names = try FileManager.default.contentsOfDirectory(atPath: docs.path).filter { !$0.hasPrefix(".") }.sorted()
        XCTAssertEqual(names, ["Contrato.prumo", "Laudo.prumo"])
        for n in names { XCTAssertTrue(PrumoVault.isSealed(url: docs.appendingPathComponent(n))) }
        let meta = docs.appendingPathComponent(".prumo")
        XCTAssertTrue(FileManager.default.fileExists(atPath: meta.appendingPathComponent("cofre.prumo").path))
        XCTAssertTrue(PrumoVault.isSealed(url: meta.appendingPathComponent("biblioteca.prumo")))
        XCTAssertFalse(FileManager.default.fileExists(atPath: meta.appendingPathComponent("library.json").path))

        // o PDF abre pela cópia de trabalho, que fica fora da pasta da biblioteca
        let laudo = try XCTUnwrap(library.items.first { $0.name == "Laudo" })
        XCTAssertTrue(laudo.meta.favorite)
        XCTAssertFalse(laudo.url.path.hasPrefix(docs.path))
        XCTAssertEqual(TestPDF.markers(try XCTUnwrap(PDFDocument(url: laudo.url)), prefix: "A"), ["MARCADOR-A-1", "MARCADOR-A-2"])

        // gravar continua cifrando
        try await library.modify(laudo) { doc in doc.removePage(at: 1) }
        let changed = try XCTUnwrap(library.item(id: laudo.id))
        XCTAssertTrue(PrumoVault.isSealed(url: changed.fileURL))
        XCTAssertEqual(PDFDocument(url: changed.url)?.pageCount, 1)
        try library.undo(changed)
        XCTAssertEqual(PDFDocument(url: try XCTUnwrap(library.item(id: laudo.id)).url)?.pageCount, 2)

        // PDF copiado direto para a pasta (app Arquivos): é cifrado na leitura
        try TestPDF.digital(pages: 1, prefix: "C").dataRepresentation()!.write(to: docs.appendingPathComponent("Solto.pdf"))
        library.reload()
        XCTAssertFalse(FileManager.default.fileExists(atPath: docs.appendingPathComponent("Solto.pdf").path))
        XCTAssertTrue(PrumoVault.isSealed(url: docs.appendingPathComponent("Solto.prumo")))
        XCTAssertEqual(library.items.count, 3)

        // trancado: nada aparece; outro início do app pede a senha e encontra tudo como estava
        library.lockVault()
        XCTAssertTrue(library.items.isEmpty)
        XCTAssertTrue(library.vaultLocked)
        let again = Library(baseDirectory: base)
        XCTAssertTrue(again.vaultLocked)
        XCTAssertTrue(again.items.isEmpty)
        XCTAssertTrue(try XCTUnwrap(again.vault).unlock(password: password))
        again.vaultUnlocked()
        XCTAssertEqual(again.items.count, 3)
        XCTAssertEqual(again.items.first { $0.name == "Laudo" }?.meta.favorite, true)

        // para o CI conferir com o código do Windows (scripts/verify_vault.py)
        if let out = ProcessInfo.processInfo.environment["PRUMO_VAULT_OUT"], !out.isEmpty {
            let dest = URL(fileURLWithPath: out).appendingPathComponent("biblioteca")
            try? FileManager.default.removeItem(at: dest)
            try FileManager.default.copyItem(at: docs, to: dest)
            var files: [String: String] = [:]
            for item in again.items {
                files[item.relativePath] = sha(try XCTUnwrap(again.vault).open(Data(contentsOf: item.fileURL)).data)
            }
            let expected: [String: Any] = ["password": password, "recovery": prepared.recovery,
                                           "files": files, "favorite": "Laudo.prumo"]
            try JSONSerialization.data(withJSONObject: expected, options: [.prettyPrinted, .sortedKeys])
                .write(to: URL(fileURLWithPath: out).appendingPathComponent("esperado.json"))
        }

        // desligar: tudo volta a ser PDF comum e o arquivo de chaves some
        let wrong = try await again.checkVaultPassword("senha errada qualquer")
        let right = try await again.checkVaultPassword(password)
        XCTAssertFalse(wrong)
        XCTAssertTrue(right)
        let back = try await again.migrateFromVault { _, _, _ in }
        XCTAssertEqual(back, 3)
        let plain = try FileManager.default.contentsOfDirectory(atPath: docs.path).filter { !$0.hasPrefix(".") }.sorted()
        XCTAssertEqual(plain, ["Contrato.pdf", "Laudo.pdf", "Solto.pdf"])
        XCTAssertNil(again.vault)
        XCTAssertFalse(FileManager.default.fileExists(atPath: meta.appendingPathComponent("cofre.prumo").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: meta.appendingPathComponent("biblioteca.prumo").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: meta.appendingPathComponent("library.json").path))
        XCTAssertEqual(again.items.first { $0.name == "Laudo" }?.meta.favorite, true)
        XCTAssertEqual(PDFDocument(url: docs.appendingPathComponent("Laudo.pdf"))?.pageCount, 2)
    }

    func testOpensALibraryCreatedOnWindows() throws {
        let (dir, info) = try vectors()
        let root = dir.deletingLastPathComponent()
        // os vetores do Windows como biblioteca: o .prumo vai para a pasta e o arquivo de chaves fica em .prumo
        try FileManager.default.copyItem(at: dir.appendingPathComponent("exemplo.prumo"),
                                         to: root.appendingPathComponent("Exemplo.prumo"))
        let library = Library(baseDirectory: TestPDF.tempDir(), libraryFolder: root)
        XCTAssertTrue(library.vaultLocked)
        XCTAssertTrue(try XCTUnwrap(library.vault).unlock(password: info["password"] as! String))
        library.vaultUnlocked()
        let item = try XCTUnwrap(library.items.first { $0.name == "Exemplo" })
        XCTAssertEqual(sha(try Data(contentsOf: item.url)), info["exemplo_sha256"] as? String)
    }
}
