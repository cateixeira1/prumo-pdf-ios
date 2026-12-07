import PDFKit
import XCTest
@testable import PrumoPDF

/// Versão 1.16.0: carimbo da assinatura com o número de série do certificado e, com certificado ICP-Brasil,
/// "Verificável em: validar.iti.gov.br"; página e posição do carimbo escolhidas arrastando; padrão por documento.
@MainActor
final class V116Tests: XCTestCase {
    var base: URL!
    var library: Library!
    let icpSerial = "1A2B3C4D5E6F708192A3B4C5D6E7F801"

    private func cleanUp() {
        for c in CertificateStore.all() where c.name.contains("TESTE") || c.name.contains("JOAO") {
            CertificateStore.remove(c)
        }
        if let base { try? FileManager.default.removeItem(at: base) }
    }

    private func fresh() {
        if let base { try? FileManager.default.removeItem(at: base) }
        base = TestPDF.tempDir()
        library = Library(baseDirectory: base)
    }

    /// Os PDFs assinados vão para o CI conferir com o pyHanko (scripts/verify_signatures.py).
    private func keep(_ data: Data, _ name: String) {
        guard let dir = ProcessInfo.processInfo.environment["PRUMO_SIGNED_OUT"], !dir.isEmpty else { return }
        let url = URL(fileURLWithPath: dir).appendingPathComponent(name)
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url)
    }

    func testSerialAndICPBrasil() throws {
        defer { cleanUp() }
        let icp = try CertificateStore.importP12(TestCertificates.icp, password: TestCertificates.password)
        XCTAssertEqual(icp.certificate.serialHex, icpSerial)
        XCTAssertTrue(icp.certificate.isICPBrasil)
        let maria = try CertificateStore.importP12(TestCertificates.maria, password: TestCertificates.password)
        XCTAssertFalse(maria.certificate.isICPBrasil, "certificado de teste comum não é ICP-Brasil")
        XCTAssertFalse(maria.certificate.serialHex.isEmpty)
        XCTAssertEqual(maria.certificate.serialHex.count % 2, 0)
    }

    func testLayoutFitsAndNeverCutsTheSerial() {
        defer { cleanUp() }
        let innerW = PDFSigner.stampSize.width - 2 * PDFSigner.stampPadX
        let innerH = PDFSigner.stampSize.height - 2 * PDFSigner.stampPadY
        let date = PDFSigner.stampDateText(Date())
        for name in ["ANA", "JOSÉ DA CONCEIÇÃO ANTÔNIO", "MARIA APARECIDA DE FÁTIMA SOUZA DOS SANTOS OLIVEIRA LIMA"] {
            for serial in ["0ABC", icpSerial, String(repeating: "7F", count: 20)] {
                let l = PDFSigner.stampLayout(name: name, dateText: date, serial: serial, icp: true)
                for line in l.lines {
                    XCTAssertLessThanOrEqual(PDFSigner.textWidth(line, size: l.size), innerW + 0.01, "\(name): \(line)")
                }
                XCTAssertLessThanOrEqual(CGFloat(l.lines.count) * l.lead, innerH + 0.01, name)
                XCTAssertTrue(l.lines.joined().replacingOccurrences(of: " ", with: "").contains(serial), "número inteiro")
                XCTAssertEqual(l.lines.last, "Verificável em: validar.iti.gov.br")
                let plain = PDFSigner.stampLayout(name: name, dateText: date, serial: serial, icp: false)
                XCTAssertFalse(plain.lines.contains { $0.contains("validar.iti.gov.br") }, "sem ICP-Brasil, sem a linha")
            }
        }
    }

    func testStampGoesWhereChosenWithSerialAndValidar() throws {
        defer { cleanUp() }
        let icp = try CertificateStore.importP12(TestCertificates.icp, password: TestCertificates.password)
        let original = try XCTUnwrap(TestPDF.digital(pages: 2).dataRepresentation())
        var o = SignOptions()
        o.pageIndex = 0
        o.spot = CGPoint(x: 0.25, y: 0.5)
        let r = try PDFSigner.signPlaced(original, certificate: icp, options: o, sign: try CertificateStore.signer(for: icp))
        XCTAssertEqual(r.page, 0)
        XCTAssertEqual(try XCTUnwrap(r.spot).x, 0.25, accuracy: 0.0001)
        XCTAssertEqual(try XCTUnwrap(r.spot).y, 0.5, accuracy: 0.0001)
        let text = String(decoding: r.data, as: UTF8.self)
        XCTAssertTrue(text.contains("validar.iti.gov.br"))
        XCTAssertTrue(text.contains(icpSerial))
        let sp = try XCTUnwrap(PDFSigner.stampPage(r.data, index: 0))
        XCTAssertEqual(sp.others.count, 1)
        let rect = try XCTUnwrap(sp.others.first)
        XCTAssertEqual(rect.minX, 0.25 * sp.size.width, accuracy: 1)
        XCTAssertEqual(rect.minY, 0.5 * sp.size.height, accuracy: 1)
        XCTAssertEqual(rect.width, PDFSigner.stampSize.width, accuracy: 1)
        XCTAssertEqual(rect.height, PDFSigner.stampSize.height, accuracy: 1)
        keep(r.data, "carimbo-icp-posicao.pdf")

        // sem ICP-Brasil: número de série, sem a linha do VALIDAR
        let maria = try CertificateStore.importP12(TestCertificates.maria, password: TestCertificates.password)
        let m = try PDFSigner.sign(original, certificate: maria, options: SignOptions(), sign: try CertificateStore.signer(for: maria))
        let mt = String(decoding: m, as: UTF8.self)
        XCTAssertTrue(mt.contains(maria.certificate.serialHex))
        XCTAssertFalse(mt.contains("validar.iti.gov.br"))
        keep(m, "carimbo-sem-icp.pdf")
    }

    func testRotatedPagesKeepTheChosenSpot() throws {
        defer { cleanUp() }
        let icp = try CertificateStore.importP12(TestCertificates.icp, password: TestCertificates.password)
        for rotation in [0, 90, 180, 270] {
            let doc = TestPDF.digital(pages: 1)
            doc.page(at: 0)?.rotation = rotation
            let data = try XCTUnwrap(doc.dataRepresentation())
            var o = SignOptions()
            o.pageIndex = 0
            o.spot = CGPoint(x: 0.1, y: 0.2)
            let signed = try PDFSigner.sign(data, certificate: icp, options: o, sign: try CertificateStore.signer(for: icp))
            let sp = try XCTUnwrap(PDFSigner.stampPage(signed, index: 0))
            let r = try XCTUnwrap(sp.others.first)
            XCTAssertEqual(r.minX / sp.size.width, 0.1, accuracy: 0.01, "giro \(rotation)")
            XCTAssertEqual(r.minY / sp.size.height, 0.2, accuracy: 0.01, "giro \(rotation)")
            keep(signed, "carimbo-giro-\(rotation).pdf")
        }
    }

    func testSuggestedSpotAvoidsExistingStamps() throws {
        defer { cleanUp() }
        let icp = try CertificateStore.importP12(TestCertificates.icp, password: TestCertificates.password)
        let joao = try CertificateStore.importP12(TestCertificates.joao, password: TestCertificates.password)
        let original = try XCTUnwrap(TestPDF.digital(pages: 1).dataRepresentation())
        var o = SignOptions()
        o.pageIndex = 0
        o.spot = CGPoint(x: 0.5, y: 0.8)
        let once = try PDFSigner.sign(original, certificate: icp, options: o, sign: try CertificateStore.signer(for: icp))
        let sp = try XCTUnwrap(PDFSigner.stampPage(once, index: 0))
        XCTAssertTrue(PDFSigner.overlaps(sp, CGPoint(x: 0.5, y: 0.8)))
        let next = PDFSigner.suggestSpot(sp, spot: CGPoint(x: 0.5, y: 0.8), position: .bottomLeft)
        XCTAssertEqual(next.x, 0.5, accuracy: 0.0001)
        XCTAssertLessThan(next.y, 0.8, "metade de baixo: o próximo sobe")
        XCTAssertFalse(PDFSigner.overlaps(sp, next))
        // sem posição escolhida: o canto padrão, afastado do carimbo que já está lá
        let twice = try PDFSigner.sign(once, certificate: joao, options: SignOptions(pageIndex: 0, spot: next),
                                       sign: try CertificateStore.signer(for: joao))
        let sp2 = try XCTUnwrap(PDFSigner.stampPage(twice, index: 0))
        XCTAssertEqual(sp2.others.count, 2)
        XCTAssertFalse(sp2.others[0].intersection(sp2.others[1]).width > 0.01 && sp2.others[0].intersection(sp2.others[1]).height > 0.01)
        let third = try PDFSigner.sign(twice, certificate: icp, options: SignOptions(position: .bottomLeft),
                                       sign: try CertificateStore.signer(for: icp))
        let sp3 = try XCTUnwrap(PDFSigner.stampPage(third, index: 0))
        XCTAssertEqual(sp3.others.count, 3)
        keep(third, "carimbo-tres-sem-sobrepor.pdf")
        // fora da página volta para dentro
        let c = PDFSigner.clamp(sp, CGPoint(x: -1, y: 5))
        XCTAssertEqual(c.x, 0)
        XCTAssertEqual(c.y * sp.size.height + PDFSigner.stampSize.height, sp.size.height, accuracy: 0.01)
    }

    func testDocumentDefaultFollowsTheSignedCopy() async throws {
        defer { cleanUp() }
        fresh()
        let icp = try CertificateStore.importP12(TestCertificates.icp, password: TestCertificates.password)
        let url = base.appendingPathComponent("Contrato.pdf")
        XCTAssertTrue(TestPDF.digital(pages: 3).write(to: url))
        let item = try XCTUnwrap(library.importFiles([url]).first)
        XCTAssertNil(item.meta.documentStampSpot)
        let signed = try await library.sign(item, with: icp,
                                            options: SignOptions(pageIndex: 1, spot: CGPoint(x: 0.6, y: 0.1), remember: true))
        let d1 = try XCTUnwrap(library.item(id: signed.id)?.meta.documentStampSpot)
        XCTAssertEqual(d1.page, 1)
        XCTAssertEqual(d1.spot.x, 0.6, accuracy: 0.0001)
        XCTAssertEqual(d1.spot.y, 0.1, accuracy: 0.0001)
        XCTAssertEqual(library.item(id: item.id)?.meta.documentStampSpot?.page, 1, "o original também")
        // guardado: continua depois de abrir a biblioteca de novo
        let again = Library(baseDirectory: base)
        XCTAssertEqual(again.item(id: signed.id)?.meta.documentStampSpot?.page, 1)
        // a próxima assinatura sem a caixa marcada tira o padrão
        let joao = try CertificateStore.importP12(TestCertificates.joao, password: TestCertificates.password)
        _ = try await library.sign(try XCTUnwrap(library.item(id: signed.id)), with: joao,
                                   options: SignOptions(pageIndex: 2, spot: CGPoint(x: 0.1, y: 0.1)))
        XCTAssertNil(library.item(id: signed.id)?.meta.documentStampSpot)
        if let data = try? Data(contentsOf: try XCTUnwrap(library.item(id: signed.id)).url) {
            keep(data, "carimbo-padrao-do-documento.pdf")
        }
    }
}
