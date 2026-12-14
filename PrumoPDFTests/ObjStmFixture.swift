import Foundation

/// PDF 1.5 feito à mão com objetos compactados (fluxo de objetos) e tabela xref em fluxo, sem compressão:
/// a estrutura dos PDFs modernos (e do Prumo depois de "Comprimir"), com o texto às claras no arquivo, para
/// conferir que a cópia com senha não deixa nada legível. Só Foundation: também roda fora do simulador.
enum ObjStmFixture {
    static let marker = "MARCADOR-OBJSTM XYZZY-42"
    static let title = "Titulo sigiloso XYZZY"

    static func make() -> Data {
        let content = "BT /F1 24 Tf 72 700 Td (\(marker)) Tj ET"
        let packed: [(Int, String)] = [
            (1, "<< /Type /Catalog /Pages 2 0 R >>"),
            (2, "<< /Type /Pages /Kids [3 0 R] /Count 1 >>"),
            (3, "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 595 842] /Contents 4 0 R /Resources << /Font << /F1 5 0 R >> >> >>"),
            (5, "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding >>"),
            (6, "<< /Title (\(title)) /Producer (Prumo PDF teste) >>"),
        ]
        var bodies = ""
        var header = ""
        for (number, body) in packed {
            header += "\(number) \(bodies.utf8.count) "
            bodies += body + "\n"
        }
        let objStm = header + "\n" + bodies
        let first = header.utf8.count + 1

        var out = Array("%PDF-1.5\n%\u{E2}\u{E3}\u{CF}\u{D3}\n".utf8)
        var offsets: [Int: Int] = [:]
        offsets[4] = out.count
        out += Array("4 0 obj\n<< /Length \(content.utf8.count) >>\nstream\n\(content)\nendstream\nendobj\n".utf8)
        offsets[7] = out.count
        out += Array("7 0 obj\n<< /Type /ObjStm /N \(packed.count) /First \(first) /Length \(objStm.utf8.count) >>\nstream\n\(objStm)\nendstream\nendobj\n".utf8)

        // xref em fluxo: W [1 4 2]; tipo 1 = posição no arquivo, tipo 2 = (fluxo de objetos, índice)
        offsets[8] = out.count
        var rows: [UInt8] = []
        func row(_ type: UInt8, _ a: Int, _ b: Int) {
            rows.append(type)
            rows += [UInt8(a >> 24 & 255), UInt8(a >> 16 & 255), UInt8(a >> 8 & 255), UInt8(a & 255)]
            rows += [UInt8(b >> 8 & 255), UInt8(b & 255)]
        }
        let index = Dictionary(uniqueKeysWithValues: packed.enumerated().map { ($0.element.0, $0.offset) })
        for number in 0..<9 {
            if number == 0 { row(0, 0, 65535) }
            else if let i = index[number] { row(2, 7, i) }
            else { row(1, offsets[number] ?? 0, 0) }
        }
        out += Array("8 0 obj\n<< /Type /XRef /Size 9 /W [1 4 2] /Index [0 9] /Root 1 0 R /Info 6 0 R /ID [<00112233445566778899AABBCCDDEEFF> <00112233445566778899AABBCCDDEEFF>] /Length \(rows.count) >>\nstream\n".utf8)
        out += rows
        out += Array("\nendstream\nendobj\nstartxref\n\(offsets[8]!)\n%%EOF\n".utf8)
        return Data(out)
    }
}
