import PDFKit
import XCTest
@testable import PrumoPDF

/// Versão 1.17.2: "Proteger com senha" grava AES-256 (revisão 6), como o Prumo para Windows. Os PDFs gerados
/// também vão para o CI conferir com o qpdf (cifra, estrutura e leitura com a senha), fora do simulador.
@MainActor
final class V1172Tests: XCTestCase {
    private let password = "Sigilo-Ana-2026"
    private var base: URL!

    override func setUp() { base = TestPDF.tempDir() }
    override func tearDown() { if let base { try? FileManager.default.removeItem(at: base) } }

    private func keep(_ data: Data, _ name: String) {
        guard let dir = ProcessInfo.processInfo.environment["PRUMO_PROTECTED_OUT"], !dir.isEmpty else { return }
        let folder = URL(fileURLWithPath: dir)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try? data.write(to: folder.appendingPathComponent(name))
    }

    private func hex(_ s: String) -> [UInt8] {
        var out: [UInt8] = []
        var it = s.makeIterator()
        while let a = it.next(), let b = it.next() { out.append(UInt8(String([a, b]), radix: 16)!) }
        return out
    }

    private func text(_ data: Data) -> String { String(decoding: data, as: UTF8.self) }

    /// Fonte "aleatória" previsível: o mesmo arquivo byte a byte.
    private struct SplitMix: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E3779B97F4A7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
            z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
            return z ^ (z >> 31)
        }
    }

    func testPrimitivesMatchStandardsAndCommonCrypto() {
        let abc = Array("abc".utf8)
        XCTAssertEqual(SHA2.sha256(abc), hex("ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"))
        XCTAssertEqual(SHA2.sha384(abc), hex("cb00753f45a35e8bb5a03d699ac65007272c32ab0eded1631a8b605a43ff5bed8086072ba1e7cc2358baeca134c825a7"))
        XCTAssertEqual(SHA2.sha512(abc), hex("ddaf35a193617abacc417349ae20413112e6fa4e89a97ea20a9eeee64b55d39a2192992a274fc1a836ba3c23a3feebbd454d4423643ce80e2a9ac94fa54ca49f"))
        let long = [UInt8](repeating: 0x61, count: 1_000)
        XCTAssertEqual(SHA2.sha256(long), SHA2.swift256(long))
        XCTAssertEqual(SHA2.sha384(long), SHA2.swift384(long))
        XCTAssertEqual(SHA2.sha512(long), SHA2.swift512(long))
        // NIST SP 800-38A, F.2.5 (CBC-AES256)
        let key = hex("603deb1015ca71be2b73aef0857d77811f352c073b6108d72d9810a30914dff4")
        let iv = hex("000102030405060708090a0b0c0d0e0f")
        let data = hex("6bc1bee22e409f96e93d7e117393172aae2d8a571e03ac9c9eb76fac45af8e51")
        let expected = hex("f58c4c04d6e5f1ba779eabfb5f7bfbd69cfc4e967edb808d679f777bc6702c7d")
        XCTAssertEqual(AESCBC.encrypt(data, key: key, iv: iv), expected)
        XCTAssertEqual(AESCBC.swift(data, key: key, iv: iv), expected)
    }

    /// Algoritmo 2.B conferido com um arquivo gravado pelo qpdf (pikepdf, como no Prumo para Windows).
    func testRevision6HashMatchesQpdf() {
        let u = hex("d865be3ba064c81e747d3178d90e8eb4d93d9914c75006621a8c0bbe04f138cd179847b4c1767bc1af060440baa30e10")
        let o = hex("0906528a8ec59d55955901696922646695dae17e2edbad7f016a35685179f75db86964e9f0bdedbeca936fb02c0ac52e")
        let pw = SecurityHandlerR6.prepared("Contrato-Ana-2026!")
        XCTAssertEqual(SecurityHandlerR6.hash(pw, salt: Array(u[32..<40]), udata: []), Array(u[0..<32]))
        XCTAssertEqual(SecurityHandlerR6.hash(pw, salt: Array(o[32..<40]), udata: u), Array(o[0..<32]))
    }

    func testProtectWritesAES256() throws {
        let library = Library(baseDirectory: base)
        let src = base.appendingPathComponent("Laudo.pdf")
        _ = TestPDF.digital(pages: 3).write(to: src)
        let item = try XCTUnwrap(library.importFiles([src]).first)
        let locked = try library.protect(item, password: password)
        let raw = try Data(contentsOf: locked.url)
        keep(raw, "protegido-pdfkit.pdf")
        let t = text(raw)
        XCTAssertTrue(t.contains("/V 5") && t.contains("/R 6") && t.contains("/AESV3"), "AES-256, revisão 6")
        XCTAssertFalse(t.contains("/AESV2"), "não é mais o AES-128 do PDFKit")
        let doc = try XCTUnwrap(PDFDocument(data: raw))
        XCTAssertTrue(doc.isEncrypted && doc.isLocked)
        XCTAssertFalse(doc.unlock(withPassword: "errada-errada-1"))
        XCTAssertTrue(doc.unlock(withPassword: password))
        XCTAssertEqual(doc.pageCount, 3)
        XCTAssertTrue((doc.page(at: 2)?.string ?? "").contains("MARCADOR-A-3"))
    }

    /// PDF moderno (objetos compactados e xref em fluxo): nada fica legível e o PDFKit abre com a senha.
    func testObjectStreamPDF() throws {
        let plain = ObjStmFixture.make()
        XCTAssertTrue(text(plain).contains("XYZZY"), "o teste começa com o texto às claras")
        XCTAssertEqual(PDFDocument(data: plain)?.pageCount, 1)
        var random = SplitMix(state: 42)
        let sealed = Data(try PDFEncryption.encrypt(plain, password: password, random: &random))
        keep(sealed, "protegido-objstm.pdf")
        XCTAssertFalse(text(sealed).contains("XYZZY"), "nem o texto da página nem o título")
        XCTAssertFalse(text(sealed).contains("/ObjStm"), "cada objeto solto, tabela xref clássica")
        let doc = try XCTUnwrap(PDFDocument(data: sealed))
        XCTAssertTrue(doc.isLocked)
        XCTAssertTrue(doc.unlock(withPassword: password))
        XCTAssertTrue((doc.page(at: 0)?.string ?? "").contains("MARCADOR-OBJSTM"))
        XCTAssertEqual(doc.documentAttributes?[PDFDocumentAttribute.titleAttribute] as? String, ObjStmFixture.title)
        // A mesma fonte aleatória dá o mesmo arquivo; outra, outro arquivo.
        var same = SplitMix(state: 42), other = SplitMix(state: 43)
        XCTAssertEqual(Data(try PDFEncryption.encrypt(plain, password: password, random: &same)), sealed)
        XCTAssertNotEqual(Data(try PDFEncryption.encrypt(plain, password: password, random: &other)), sealed)
    }

    func testWeakPasswordIsRefusedByTheLibrary() throws {
        let library = Library(baseDirectory: base)
        let src = base.appendingPathComponent("Contrato.pdf")
        _ = TestPDF.digital(pages: 1).write(to: src)
        let item = try XCTUnwrap(library.importFiles([src]).first)
        for weak in ["abc", "Sigilo2026", "123456789012345", "abcdefgh-1234-x"] {
            XCTAssertThrowsError(try library.protect(item, password: weak), weak)
        }
    }

    func testAlreadyEncryptedIsRefused() throws {
        let src = base.appendingPathComponent("Antigo.pdf")
        let doc = TestPDF.digital(pages: 1)
        XCTAssertTrue(doc.write(to: src, withOptions: [.userPasswordOption: "abc", .ownerPasswordOption: "abc"]))
        XCTAssertThrowsError(try PDFEncryption.encrypt(try Data(contentsOf: src), password: password)) { error in
            XCTAssertEqual(error as? PDFEncryptionError, .alreadyEncrypted)
        }
        var random = SplitMix(state: 1)
        let sealed = Data(try PDFEncryption.encrypt(ObjStmFixture.make(), password: password, random: &random))
        XCTAssertThrowsError(try PDFEncryption.encrypt(sealed, password: password))
    }
}
