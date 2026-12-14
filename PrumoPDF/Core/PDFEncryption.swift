import Foundation
#if canImport(CommonCrypto)
import CommonCrypto
#endif

// Senha no PDF com AES-256: o "security handler" padrão do PDF, revisão 6 (ISO 32000-2), a mesma cifra do
// "Proteger com senha" do Prumo para Windows (pikepdf/qpdf, R=6) e do Got It!. Qualquer leitor de PDF abre
// com a senha (Arquivos, Adobe, Edge, Chrome).
//
// O PDFKit só grava 40/128 bits (até a 1.17.1 o Prumo gravava AES-128, V4/R4), sem opção pública para
// AES-256. Por isso a cifra é feita aqui: o PDF é lido objeto por objeto pelo PDFFile (inclusive objetos
// compactados e xref em fluxo) e gravado de novo, com tabela xref clássica, cada texto e cada fluxo cifrados
// (AES-256-CBC, IV aleatório para cada um) e o dicionário /Encrypt. Tudo na memória: nenhuma cópia sem senha
// vai para o disco.
//
// A mesma senha abre o documento e dá todas as permissões (como no Windows): não há uma segunda senha de
// "proprietário" para esquecer.
//
// SHA-2, AES e o algoritmo 2.B vêm do módulo GotItPDF do Got It! para iPhone (mesmo autor, cedidos ao Prumo
// sob a licença MIT), conferidos lá contra o qpdf e os vetores do FIPS.

enum PDFEncryptionError: Error, Equatable {
    case alreadyEncrypted
    case unreadable(String)
}

enum PDFEncryption {
    static func encrypt(_ pdf: Data, password: String) throws -> Data {
        var random = SystemRandomNumberGenerator()
        return Data(try encrypt(pdf, password: password, random: &random))
    }

    /// Com uma fonte de aleatoriedade escolhida, para os testes (chave do arquivo, sais e IVs vêm dela).
    static func encrypt<R: RandomNumberGenerator>(_ pdf: Data, password: String, random: inout R) throws -> [UInt8] {
        let file: PDFFile
        do { file = try PDFFile(pdf) } catch { throw PDFEncryptionError.unreadable("\(error)") }
        if file.isEncrypted { throw PDFEncryptionError.alreadyEncrypted }
        guard let (rootNumber, _) = file.rootRef else { throw PDFEncryptionError.unreadable("sem catálogo") }

        // Todos os objetos, menos os que só existem para a estrutura antiga (fluxos de objetos e de xref):
        // o arquivo novo tem tabela xref clássica e cada objeto solto.
        let objectStreams = Set(file.compressed.values.map { $0.stream })
        var objects: [Int: (gen: Int, value: PDFObject)] = [:]
        for number in Set(file.offsets.keys).union(file.compressed.keys) where number > 0 && !objectStreams.contains(number) {
            let value: PDFObject
            do { value = try file.object(number) } catch { throw PDFEncryptionError.unreadable("\(error)") }
            if case .stream(let d, _) = value, let type = d["Type"]?.nameValue, type == "XRef" || type == "ObjStm" { continue }
            objects[number] = (file.generation(number), value)
        }
        guard let rootObject = objects[rootNumber], case .dict(var root) = rootObject.value else {
            throw PDFEncryptionError.unreadable("catálogo")
        }

        // AES-256 (revisão 6) é anunciado no PDF 1.7 pela extensão nível 8 da Adobe; no PDF 2.0 já é padrão.
        let version = headerVersion(file.bytes)
        let header = version >= 2.0 ? "2.0" : "1.7"
        if version < 2.0, root["Extensions"] == nil {
            root["Extensions"] = .dict(PDFDict(entries: [("ADBE", .dict(PDFDict(entries: [
                ("BaseVersion", .name("1.7")), ("ExtensionLevel", .number("8"))])))]))
            objects[rootNumber] = (rootObject.gen, .dict(root))
        }

        let keys = SecurityHandlerR6.make(password: password, random: &random)
        func seal(_ plain: [UInt8]) -> [UInt8] {
            let iv = (0..<16).map { _ in UInt8.random(in: 0...255, using: &random) }
            return iv + AESCBC.encrypt(AESCBC.pad(plain), key: keys.fileKey, iv: iv)
        }

        let encryptNumber = (objects.keys.max() ?? 0) + 1
        var out: [UInt8] = Array("%PDF-\(header)\n%".utf8) + [0xE2, 0xE3, 0xCF, 0xD3, 10]
        var offsets: [Int: (offset: Int, gen: Int)] = [:]
        for number in objects.keys.sorted() {
            guard let object = objects[number] else { continue }
            offsets[number] = (out.count, object.gen)
            out += Array("\(number) \(object.gen) obj\n".utf8)
            if case .stream(var d, let raw) = object.value {
                let sealed = seal(raw)
                d["Length"] = .number(String(sealed.count))
                PDFBytesWriter.write(.dict(d), into: &out, string: seal)
                out += Array("\nstream\n".utf8) + sealed + Array("\nendstream".utf8)
            } else {
                PDFBytesWriter.write(object.value, into: &out, string: seal)
            }
            out += Array("\nendobj\n".utf8)
        }
        offsets[encryptNumber] = (out.count, 0)
        out += Array("\(encryptNumber) 0 obj\n".utf8)
        PDFBytesWriter.write(keys.dictionary, into: &out)                // os textos do /Encrypt ficam como estão
        out += Array("\nendobj\n".utf8)

        let size = encryptNumber + 1
        let xref = out.count
        out += Array("xref\n0 \(size)\n0000000000 65535 f \n".utf8)
        for number in 1..<size {
            if let entry = offsets[number] {
                out += Array(String(format: "%010d %05d n \n", entry.offset, entry.gen).utf8)
            } else {
                out += Array("0000000000 00000 f \n".utf8)
            }
        }
        // O /ID entra na chave de nenhum objeto na revisão 6, mas o padrão pede que exista num PDF cifrado.
        var ids: [[UInt8]] = file.trailer["ID"]?.arrayValue?.compactMap { if case .string(let s) = $0 { return s } else { return nil } } ?? []
        if ids.isEmpty { ids = [(0..<16).map { _ in UInt8.random(in: 0...255, using: &random) }] }
        var trailer = PDFDict(entries: [("Size", .number(String(size))), ("Root", .ref(rootNumber, rootObject.gen))])
        if let info = file.trailer["Info"]?.refValue, objects[info.0] != nil { trailer["Info"] = .ref(info.0, info.1) }
        trailer["ID"] = .array([.string(ids[0]), .string(ids.count > 1 ? ids[1] : ids[0])])
        trailer["Encrypt"] = .ref(encryptNumber, 0)
        out += Array("trailer\n".utf8)
        PDFBytesWriter.write(.dict(trailer), into: &out)                // o trailer nunca é cifrado
        out += Array("\nstartxref\n\(xref)\n%%EOF\n".utf8)
        return out
    }

    /// Versão do cabeçalho "%PDF-1.x" (1.4 se não der para ler).
    static func headerVersion(_ bytes: [UInt8]) -> Double {
        let head = String(decoding: bytes.prefix(16), as: UTF8.self)
        guard let r = head.range(of: "%PDF-") else { return 1.4 }
        let digits = head[r.upperBound...].prefix { "0123456789.".contains($0) }
        return Double(digits) ?? 1.4
    }
}

/// Grava objetos do PDFFile como bytes, com uma função aplicada a cada texto (a cifra).
enum PDFBytesWriter {
    static func write(_ o: PDFObject, into out: inout [UInt8], string: ([UInt8]) -> [UInt8] = { $0 }) {
        switch o {
        case .null: out += Array("null".utf8)
        case .bool(let v): out += Array((v ? "true" : "false").utf8)
        case .number(let s): out += Array(s.utf8)
        case .name(let n): name(n, into: &out)
        case .string(let s): hex(string(s), into: &out)
        case .array(let items):
            out.append(UInt8(ascii: "["))
            for (i, item) in items.enumerated() {
                if i > 0 { out.append(32) }
                write(item, into: &out, string: string)
            }
            out.append(UInt8(ascii: "]"))
        case .dict(let d), .stream(let d, _):
            out += Array("<<".utf8)
            for (key, value) in d.entries {
                name(key, into: &out)
                out.append(32)
                write(value, into: &out, string: string)
                out.append(32)
            }
            out += Array(">>".utf8)
        case .ref(let n, let g): out += Array("\(n) \(g) R".utf8)
        }
    }

    /// Nome com a barra. O PDFLexer guarda os escapes #xx como estão no arquivo (o "#" fica); o que não for
    /// ASCII visível (nem delimitador) vira #xx, como o padrão manda.
    static func name(_ n: String, into out: inout [UInt8]) {
        out.append(UInt8(ascii: "/"))
        for b in n.utf8 {
            if b > 32, b < 127, !PDFLexer.isDelim(b) {
                out.append(b)
            } else {
                out += Array(String(format: "#%02X", b).utf8)
            }
        }
    }

    static func hex(_ bytes: [UInt8], into out: inout [UInt8]) {
        let digits = Array("0123456789ABCDEF".utf8)
        out.reserveCapacity(out.count + bytes.count * 2 + 2)
        out.append(UInt8(ascii: "<"))
        for b in bytes { out.append(digits[Int(b >> 4)]); out.append(digits[Int(b & 15)]) }
        out.append(UInt8(ascii: ">"))
    }
}

// MARK: - Revisão 6 (ISO 32000-2, 7.6.4.4, algoritmos 8, 9, 10 e 2.B)

struct SecurityHandlerR6 {
    let fileKey: [UInt8]
    let dictionary: PDFObject

    /// Todas as permissões (imprimir, copiar, editar): quem protege o documento é a senha.
    static let permissions: Int32 = -4

    static func make<R: RandomNumberGenerator>(password: String, random: inout R) -> SecurityHandlerR6 {
        func bytes(_ n: Int) -> [UInt8] { (0..<n).map { _ in UInt8.random(in: 0...255, using: &random) } }
        let pw = prepared(password)
        let fileKey = bytes(32)
        let zeroIV = [UInt8](repeating: 0, count: 16)

        let userValidation = bytes(8), userKeySalt = bytes(8)
        let u = hash(pw, salt: userValidation, udata: []) + userValidation + userKeySalt
        let ue = AESCBC.encrypt(fileKey, key: hash(pw, salt: userKeySalt, udata: []), iv: zeroIV)

        let ownerValidation = bytes(8), ownerKeySalt = bytes(8)
        let o = hash(pw, salt: ownerValidation, udata: u) + ownerValidation + ownerKeySalt
        let oe = AESCBC.encrypt(fileKey, key: hash(pw, salt: ownerKeySalt, udata: u), iv: zeroIV)

        let p = UInt32(bitPattern: permissions)
        var perms: [UInt8] = (0..<4).map { UInt8(truncatingIfNeeded: p >> (8 * UInt32($0))) }
        perms += [0xFF, 0xFF, 0xFF, 0xFF, UInt8(ascii: "T"), UInt8(ascii: "a"), UInt8(ascii: "d"), UInt8(ascii: "b")] + bytes(4)
        let permsSealed = AESCBC.encrypt(perms, key: fileKey, iv: zeroIV)      // um bloco: o mesmo que ECB

        let dictionary = PDFObject.dict(PDFDict(entries: [
            ("Filter", .name("Standard")), ("V", .number("5")), ("R", .number("6")), ("Length", .number("256")),
            ("CF", .dict(PDFDict(entries: [("StdCF", .dict(PDFDict(entries: [
                ("AuthEvent", .name("DocOpen")), ("CFM", .name("AESV3")), ("Length", .number("32"))])))]))),
            ("StmF", .name("StdCF")), ("StrF", .name("StdCF")),
            ("O", .string(o)), ("U", .string(u)), ("OE", .string(oe)), ("UE", .string(ue)),
            ("P", .number(String(permissions))), ("Perms", .string(permsSealed)), ("EncryptMetadata", .bool(true)),
        ]))
        return SecurityHandlerR6(fileKey: fileKey, dictionary: dictionary)
    }

    /// A senha como a revisão 6 lê: Unicode normalizado (NFKC, a normalização do SASLprep), em UTF-8, no
    /// máximo 127 bytes.
    static func prepared(_ password: String) -> [UInt8] {
        Array(Array(password.precomposedStringWithCompatibilityMapping.utf8).prefix(127))
    }

    /// Algoritmo 2.B: o hash da revisão 6.
    static func hash(_ password: [UInt8], salt: [UInt8], udata: [UInt8]) -> [UInt8] {
        var k = SHA2.sha256(password + salt + udata)
        var round = 0
        while true {
            let block = password + k + udata
            var k1 = [UInt8]()
            k1.reserveCapacity(block.count * 64)
            for _ in 0..<64 { k1 += block }
            let e = AESCBC.encrypt(k1, key: Array(k[0..<16]), iv: Array(k[16..<32]))
            // Os 16 primeiros bytes de E como número de 128 bits, módulo 3 (256 ≡ 1 mod 3: a soma dos bytes).
            switch e.prefix(16).reduce(0, { $0 + Int($1) }) % 3 {
            case 0: k = SHA2.sha256(e)
            case 1: k = SHA2.sha384(e)
            default: k = SHA2.sha512(e)
            }
            round += 1
            if round >= 64 && Int(e[e.count - 1]) <= round - 32 { break }
        }
        return Array(k.prefix(32))
    }
}

// MARK: - SHA-2 e AES

// No iPhone, SHA-2 e AES-CBC passam pelo CommonCrypto; o código em Swift abaixo é o mesmo algoritmo, usado
// no Linux (onde os testes do motor também rodam) e conferido contra o CommonCrypto e os vetores do FIPS.

enum SHA2 {
    static func sha256(_ data: [UInt8]) -> [UInt8] {
        #if canImport(CommonCrypto)
        var out = [UInt8](repeating: 0, count: Int(CC_SHA256_DIGEST_LENGTH))
        _ = CC_SHA256(data, CC_LONG(data.count), &out)
        return out
        #else
        return swift256(data)
        #endif
    }

    static func sha384(_ data: [UInt8]) -> [UInt8] {
        #if canImport(CommonCrypto)
        var out = [UInt8](repeating: 0, count: Int(CC_SHA384_DIGEST_LENGTH))
        _ = CC_SHA384(data, CC_LONG(data.count), &out)
        return out
        #else
        return swift384(data)
        #endif
    }

    static func sha512(_ data: [UInt8]) -> [UInt8] {
        #if canImport(CommonCrypto)
        var out = [UInt8](repeating: 0, count: Int(CC_SHA512_DIGEST_LENGTH))
        _ = CC_SHA512(data, CC_LONG(data.count), &out)
        return out
        #else
        return swift512(data)
        #endif
    }

    private static let k256: [UInt32] = [
        0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
        0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
        0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
        0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
        0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
        0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
        0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
        0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2]

    private static let k512: [UInt64] = [
        0x428a2f98d728ae22, 0x7137449123ef65cd, 0xb5c0fbcfec4d3b2f, 0xe9b5dba58189dbbc, 0x3956c25bf348b538,
        0x59f111f1b605d019, 0x923f82a4af194f9b, 0xab1c5ed5da6d8118, 0xd807aa98a3030242, 0x12835b0145706fbe,
        0x243185be4ee4b28c, 0x550c7dc3d5ffb4e2, 0x72be5d74f27b896f, 0x80deb1fe3b1696b1, 0x9bdc06a725c71235,
        0xc19bf174cf692694, 0xe49b69c19ef14ad2, 0xefbe4786384f25e3, 0x0fc19dc68b8cd5b5, 0x240ca1cc77ac9c65,
        0x2de92c6f592b0275, 0x4a7484aa6ea6e483, 0x5cb0a9dcbd41fbd4, 0x76f988da831153b5, 0x983e5152ee66dfab,
        0xa831c66d2db43210, 0xb00327c898fb213f, 0xbf597fc7beef0ee4, 0xc6e00bf33da88fc2, 0xd5a79147930aa725,
        0x06ca6351e003826f, 0x142929670a0e6e70, 0x27b70a8546d22ffc, 0x2e1b21385c26c926, 0x4d2c6dfc5ac42aed,
        0x53380d139d95b3df, 0x650a73548baf63de, 0x766a0abb3c77b2a8, 0x81c2c92e47edaee6, 0x92722c851482353b,
        0xa2bfe8a14cf10364, 0xa81a664bbc423001, 0xc24b8b70d0f89791, 0xc76c51a30654be30, 0xd192e819d6ef5218,
        0xd69906245565a910, 0xf40e35855771202a, 0x106aa07032bbd1b8, 0x19a4c116b8d2d0c8, 0x1e376c085141ab53,
        0x2748774cdf8eeb99, 0x34b0bcb5e19b48a8, 0x391c0cb3c5c95a63, 0x4ed8aa4ae3418acb, 0x5b9cca4f7763e373,
        0x682e6ff3d6b2b8a3, 0x748f82ee5defb2fc, 0x78a5636f43172f60, 0x84c87814a1f0ab72, 0x8cc702081a6439ec,
        0x90befffa23631e28, 0xa4506cebde82bde9, 0xbef9a3f7b2c67915, 0xc67178f2e372532b, 0xca273eceea26619c,
        0xd186b8c721c0c207, 0xeada7dd6cde0eb1e, 0xf57d4f7fee6ed178, 0x06f067aa72176fba, 0x0a637dc5a2c898a6,
        0x113f9804bef90dae, 0x1b710b35131c471b, 0x28db77f523047d84, 0x32caab7b40c72493, 0x3c9ebe0a15c9bebc,
        0x431d67c49c100d4c, 0x4cc5d4becb3e42b6, 0x597f299cfc657e2a, 0x5fcb6fab3ad6faec, 0x6c44198c4a475817]

    static func swift256(_ data: [UInt8]) -> [UInt8] {
        var h: [UInt32] = [0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a, 0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19]
        var msg = data
        let bitLength = UInt64(data.count) &* 8
        msg.append(0x80)
        while msg.count % 64 != 56 { msg.append(0) }
        for i in (0..<8).reversed() { msg.append(UInt8(truncatingIfNeeded: bitLength >> (UInt64(i) * 8))) }
        var w = [UInt32](repeating: 0, count: 64)
        func rotr(_ x: UInt32, _ n: UInt32) -> UInt32 { (x >> n) | (x << (32 - n)) }
        for chunk in stride(from: 0, to: msg.count, by: 64) {
            for t in 0..<16 {
                let i = chunk + t * 4
                w[t] = UInt32(msg[i]) << 24 | UInt32(msg[i + 1]) << 16 | UInt32(msg[i + 2]) << 8 | UInt32(msg[i + 3])
            }
            for t in 16..<64 {
                let s0 = rotr(w[t - 15], 7) ^ rotr(w[t - 15], 18) ^ (w[t - 15] >> 3)
                let s1 = rotr(w[t - 2], 17) ^ rotr(w[t - 2], 19) ^ (w[t - 2] >> 10)
                w[t] = w[t - 16] &+ s0 &+ w[t - 7] &+ s1
            }
            var a = h[0], b = h[1], c = h[2], d = h[3], e = h[4], f = h[5], g = h[6], hh = h[7]
            for t in 0..<64 {
                let t1 = hh &+ (rotr(e, 6) ^ rotr(e, 11) ^ rotr(e, 25)) &+ ((e & f) ^ (~e & g)) &+ k256[t] &+ w[t]
                let t2 = (rotr(a, 2) ^ rotr(a, 13) ^ rotr(a, 22)) &+ ((a & b) ^ (a & c) ^ (b & c))
                hh = g; g = f; f = e; e = d &+ t1; d = c; c = b; b = a; a = t1 &+ t2
            }
            h[0] = h[0] &+ a; h[1] = h[1] &+ b; h[2] = h[2] &+ c; h[3] = h[3] &+ d
            h[4] = h[4] &+ e; h[5] = h[5] &+ f; h[6] = h[6] &+ g; h[7] = h[7] &+ hh
        }
        return h.flatMap { v in (0..<4).map { UInt8(truncatingIfNeeded: v >> (24 - UInt32($0) * 8)) } }
    }

    static func swift384(_ data: [UInt8]) -> [UInt8] {
        Array(sha512core(data, iv: [0xcbbb9d5dc1059ed8, 0x629a292a367cd507, 0x9159015a3070dd17, 0x152fecd8f70e5939,
                                    0x67332667ffc00b31, 0x8eb44a8768581511, 0xdb0c2e0d64f98fa7, 0x47b5481dbefa4fa4]).prefix(48))
    }

    static func swift512(_ data: [UInt8]) -> [UInt8] {
        sha512core(data, iv: [0x6a09e667f3bcc908, 0xbb67ae8584caa73b, 0x3c6ef372fe94f82b, 0xa54ff53a5f1d36f1,
                              0x510e527fade682d1, 0x9b05688c2b3e6c1f, 0x1f83d9abfb41bd6b, 0x5be0cd19137e2179])
    }

    private static func sha512core(_ data: [UInt8], iv: [UInt64]) -> [UInt8] {
        var h = iv
        var msg = data
        let bitLength = UInt64(data.count) &* 8
        msg.append(0x80)
        while msg.count % 128 != 112 { msg.append(0) }
        msg.append(contentsOf: [UInt8](repeating: 0, count: 8))      // 64 bits altos do tamanho de 128 bits
        for i in (0..<8).reversed() { msg.append(UInt8(truncatingIfNeeded: bitLength >> (UInt64(i) * 8))) }
        var w = [UInt64](repeating: 0, count: 80)
        func rotr(_ x: UInt64, _ n: UInt64) -> UInt64 { (x >> n) | (x << (64 - n)) }
        for chunk in stride(from: 0, to: msg.count, by: 128) {
            for t in 0..<16 {
                var v: UInt64 = 0
                for j in 0..<8 { v = v << 8 | UInt64(msg[chunk + t * 8 + j]) }
                w[t] = v
            }
            for t in 16..<80 {
                let s0 = rotr(w[t - 15], 1) ^ rotr(w[t - 15], 8) ^ (w[t - 15] >> 7)
                let s1 = rotr(w[t - 2], 19) ^ rotr(w[t - 2], 61) ^ (w[t - 2] >> 6)
                w[t] = w[t - 16] &+ s0 &+ w[t - 7] &+ s1
            }
            var a = h[0], b = h[1], c = h[2], d = h[3], e = h[4], f = h[5], g = h[6], hh = h[7]
            for t in 0..<80 {
                let t1 = hh &+ (rotr(e, 14) ^ rotr(e, 18) ^ rotr(e, 41)) &+ ((e & f) ^ (~e & g)) &+ k512[t] &+ w[t]
                let t2 = (rotr(a, 28) ^ rotr(a, 34) ^ rotr(a, 39)) &+ ((a & b) ^ (a & c) ^ (b & c))
                hh = g; g = f; f = e; e = d &+ t1; d = c; c = b; b = a; a = t1 &+ t2
            }
            h[0] = h[0] &+ a; h[1] = h[1] &+ b; h[2] = h[2] &+ c; h[3] = h[3] &+ d
            h[4] = h[4] &+ e; h[5] = h[5] &+ f; h[6] = h[6] &+ g; h[7] = h[7] &+ hh
        }
        return h.flatMap { v in (0..<8).map { UInt8(truncatingIfNeeded: v >> (56 - UInt64($0) * 8)) } }
    }
}

/// Cifra AES (FIPS-197) com chave de 128 ou 256 bits.
struct AESEncryptor {
    private static let sbox: [UInt8] = [
        0x63, 0x7c, 0x77, 0x7b, 0xf2, 0x6b, 0x6f, 0xc5, 0x30, 0x01, 0x67, 0x2b, 0xfe, 0xd7, 0xab, 0x76,
        0xca, 0x82, 0xc9, 0x7d, 0xfa, 0x59, 0x47, 0xf0, 0xad, 0xd4, 0xa2, 0xaf, 0x9c, 0xa4, 0x72, 0xc0,
        0xb7, 0xfd, 0x93, 0x26, 0x36, 0x3f, 0xf7, 0xcc, 0x34, 0xa5, 0xe5, 0xf1, 0x71, 0xd8, 0x31, 0x15,
        0x04, 0xc7, 0x23, 0xc3, 0x18, 0x96, 0x05, 0x9a, 0x07, 0x12, 0x80, 0xe2, 0xeb, 0x27, 0xb2, 0x75,
        0x09, 0x83, 0x2c, 0x1a, 0x1b, 0x6e, 0x5a, 0xa0, 0x52, 0x3b, 0xd6, 0xb3, 0x29, 0xe3, 0x2f, 0x84,
        0x53, 0xd1, 0x00, 0xed, 0x20, 0xfc, 0xb1, 0x5b, 0x6a, 0xcb, 0xbe, 0x39, 0x4a, 0x4c, 0x58, 0xcf,
        0xd0, 0xef, 0xaa, 0xfb, 0x43, 0x4d, 0x33, 0x85, 0x45, 0xf9, 0x02, 0x7f, 0x50, 0x3c, 0x9f, 0xa8,
        0x51, 0xa3, 0x40, 0x8f, 0x92, 0x9d, 0x38, 0xf5, 0xbc, 0xb6, 0xda, 0x21, 0x10, 0xff, 0xf3, 0xd2,
        0xcd, 0x0c, 0x13, 0xec, 0x5f, 0x97, 0x44, 0x17, 0xc4, 0xa7, 0x7e, 0x3d, 0x64, 0x5d, 0x19, 0x73,
        0x60, 0x81, 0x4f, 0xdc, 0x22, 0x2a, 0x90, 0x88, 0x46, 0xee, 0xb8, 0x14, 0xde, 0x5e, 0x0b, 0xdb,
        0xe0, 0x32, 0x3a, 0x0a, 0x49, 0x06, 0x24, 0x5c, 0xc2, 0xd3, 0xac, 0x62, 0x91, 0x95, 0xe4, 0x79,
        0xe7, 0xc8, 0x37, 0x6d, 0x8d, 0xd5, 0x4e, 0xa9, 0x6c, 0x56, 0xf4, 0xea, 0x65, 0x7a, 0xae, 0x08,
        0xba, 0x78, 0x25, 0x2e, 0x1c, 0xa6, 0xb4, 0xc6, 0xe8, 0xdd, 0x74, 0x1f, 0x4b, 0xbd, 0x8b, 0x8a,
        0x70, 0x3e, 0xb5, 0x66, 0x48, 0x03, 0xf6, 0x0e, 0x61, 0x35, 0x57, 0xb9, 0x86, 0xc1, 0x1d, 0x9e,
        0xe1, 0xf8, 0x98, 0x11, 0x69, 0xd9, 0x8e, 0x94, 0x9b, 0x1e, 0x87, 0xe9, 0xce, 0x55, 0x28, 0xdf,
        0x8c, 0xa1, 0x89, 0x0d, 0xbf, 0xe6, 0x42, 0x68, 0x41, 0x99, 0x2d, 0x0f, 0xb0, 0x54, 0xbb, 0x16]

    private let roundKeys: [UInt8]
    private let rounds: Int

    init(key: [UInt8]) {
        precondition(key.count == 16 || key.count == 32, "AES-128 ou AES-256")
        let nk = key.count / 4
        rounds = nk + 6
        var w = key
        var rcon: UInt8 = 1
        var i = nk
        while i < 4 * (rounds + 1) {
            var t = Array(w[(i - 1) * 4..<i * 4])
            if i % nk == 0 {
                t = [Self.sbox[Int(t[1])] ^ rcon, Self.sbox[Int(t[2])], Self.sbox[Int(t[3])], Self.sbox[Int(t[0])]]
                rcon = rcon << 1 ^ (rcon & 0x80 != 0 ? 0x1b : 0)
            } else if nk > 6 && i % nk == 4 {
                t = t.map { Self.sbox[Int($0)] }
            }
            for j in 0..<4 { w.append(w[(i - nk) * 4 + j] ^ t[j]) }
            i += 1
        }
        roundKeys = w
    }

    @inline(__always) private static func xtime(_ b: UInt8) -> UInt8 { b << 1 ^ (b & 0x80 != 0 ? 0x1b : 0) }

    func encryptBlock(_ input: ArraySlice<UInt8>) -> [UInt8] {
        var s = Array(input)
        for j in 0..<16 { s[j] ^= roundKeys[j] }
        for round in 1...rounds {
            for j in 0..<16 { s[j] = Self.sbox[Int(s[j])] }
            // ShiftRows (estado por colunas: byte r + 4c).
            s = [s[0], s[5], s[10], s[15], s[4], s[9], s[14], s[3], s[8], s[13], s[2], s[7], s[12], s[1], s[6], s[11]]
            if round != rounds {
                for c in 0..<4 {
                    let a0 = s[4 * c], a1 = s[4 * c + 1], a2 = s[4 * c + 2], a3 = s[4 * c + 3]
                    let all = a0 ^ a1 ^ a2 ^ a3
                    s[4 * c] = a0 ^ all ^ Self.xtime(a0 ^ a1)
                    s[4 * c + 1] = a1 ^ all ^ Self.xtime(a1 ^ a2)
                    s[4 * c + 2] = a2 ^ all ^ Self.xtime(a2 ^ a3)
                    s[4 * c + 3] = a3 ^ all ^ Self.xtime(a3 ^ a0)
                }
            }
            for j in 0..<16 { s[j] ^= roundKeys[round * 16 + j] }
        }
        return s
    }
}

enum AESCBC {
    /// AES-CBC de `data` (múltiplo de 16 bytes: quem chama completa).
    static func encrypt(_ data: [UInt8], key: [UInt8], iv: [UInt8]) -> [UInt8] {
        precondition(data.count % 16 == 0 && iv.count == 16)
        #if canImport(CommonCrypto)
        return system(data, key: key, iv: iv)
        #else
        return swift(data, key: key, iv: iv)
        #endif
    }

    /// A versão em Swift, também no iPhone (para os testes que comparam com o CommonCrypto).
    static func swift(_ data: [UInt8], key: [UInt8], iv: [UInt8]) -> [UInt8] {
        let aes = AESEncryptor(key: key)
        var out = [UInt8]()
        out.reserveCapacity(data.count)
        var previous = iv
        var block = [UInt8](repeating: 0, count: 16)
        for start in stride(from: 0, to: data.count, by: 16) {
            for j in 0..<16 { block[j] = data[start + j] ^ previous[j] }
            previous = aes.encryptBlock(block[...])
            out.append(contentsOf: previous)
        }
        return out
    }

    #if canImport(CommonCrypto)
    static func system(_ data: [UInt8], key: [UInt8], iv: [UInt8]) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: data.count + 16)
        var moved = 0
        let status = CCCrypt(CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmAES), 0,   // sem padding: quem chama completa
                             key, key.count, iv, data, data.count, &out, out.count, &moved)
        precondition(status == kCCSuccess, "CCCrypt: \(status)")
        return Array(out.prefix(moved))
    }
    #endif

    /// Padding PKCS#7 (sempre de 1 a 16 bytes), como o padrão do PDF pede para textos e fluxos.
    static func pad(_ data: [UInt8]) -> [UInt8] {
        let n = 16 - data.count % 16
        return data + [UInt8](repeating: UInt8(n), count: n)
    }
}
