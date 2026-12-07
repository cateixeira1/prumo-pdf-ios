import CoreText
import CryptoKit
import Foundation
import LocalAuthentication
import PDFKit
import Security
import UIKit

/// Certificado A1 guardado nas Chaves (Keychain) do iPhone, só neste aparelho.
struct SigningCertificate: Identifiable, Hashable {
    let id: String              // SHA-1 do certificado
    let certificate: X509Certificate
    let chain: [[UInt8]]
    /// A chave só é usada depois do Face ID ou do código do iPhone, exigidos pelo próprio iOS (controle de
    /// acesso das Chaves). Sem código no iPhone não dá: aí quem pede a confirmação é o Prumo.
    var systemProtected: Bool = false

    var name: String { certificate.holderName }
    var issuer: String { certificate.issuerCN }
    var expired: Bool { certificate.expired }

    static func == (a: SigningCertificate, b: SigningCertificate) -> Bool { a.id == b.id }
    func hash(into h: inout Hasher) { h.combine(id) }
}

/// As Chaves do iPhone: o certificado e a chave ficam lá (acessíveis só com o iPhone desbloqueado,
/// sem ir para o iCloud nem para backups). A senha do arquivo .pfx não é guardada.
enum CertificateStore {
    static let service = "br.com.prumopdf.certificados"

    #if DEBUG && targetEnvironment(simulator)
    /// Só no simulador sem assinatura (CI): se as Chaves recusarem por falta de direitos (-34018), os
    /// certificados ficam na memória enquanto o app estiver aberto. No iPhone, sempre vão para as Chaves.
    private static var memory: [String: (identity: SecIdentity, cert: SigningCertificate)] = [:]
    private static func useMemory(_ status: OSStatus) -> Bool {
        guard status == errSecMissingEntitlement else { return false }
        print("Chaves do simulador indisponíveis (-34018): certificado guardado na memória (só nos testes).")
        return true
    }
    #endif

    static func importP12(_ data: Data, password: String) throws -> SigningCertificate {
        var items: CFArray?
        let status = SecPKCS12Import(data as CFData, [kSecImportExportPassphrase as String: password] as CFDictionary, &items)
        switch status {
        case errSecSuccess: break
        case errSecAuthFailed, errSecPkcs12VerifyFailure:
            throw UserFacingError(L("Senha do certificado incorreta."))
        default:
            throw UserFacingError(LF("Não foi possível ler o certificado (código {}). Use o arquivo .pfx ou .p12 do certificado A1.", status))
        }
        guard let list = items as? [[String: Any]], let first = list.first,
              let identityRef = first[kSecImportItemIdentity as String] else {
            throw UserFacingError(L("O arquivo não tem a chave do certificado."))
        }
        let identity = identityRef as! SecIdentity   // swiftlint:disable:this force_cast
        var certRef: SecCertificate?
        guard SecIdentityCopyCertificate(identity, &certRef) == errSecSuccess, let cert = certRef else {
            throw UserFacingError(L("O arquivo não tem o certificado."))
        }
        let der = [UInt8](SecCertificateCopyData(cert) as Data)
        let x509 = try parse(der)
        let chain = ((first[kSecImportItemCertChain as String] as? [SecCertificate]) ?? [])
            .map { [UInt8](SecCertificateCopyData($0) as Data) }
            .filter { $0 != der }
        // A chave vai para as Chaves com controle de acesso do iOS (Face ID ou código a cada uso, só neste
        // aparelho, só com código definido). Se não der (iPhone sem código), vai a identidade como antes.
        let label = "Prumo PDF – \(x509.holderName)"
        var systemProtected = false
        var st = errSecUnimplemented
        if protectedAddAllowed {
            st = addProtected(identity: identity, certificate: cert, label: label)
            if st == errSecSuccess {
                let probe = SigningCertificate(id: x509.sha1, certificate: x509, chain: chain)
                if Self.identity(for: probe) != nil {
                    systemProtected = true
                } else {
                    deleteKeyAndCertificate(identity: identity, certificate: cert)   // não formou o par: volta ao jeito antigo
                    st = errSecItemNotFound
                }
            }
        }
        if !systemProtected {
            let add: [String: Any] = [
                kSecValueRef as String: identity,
                kSecAttrLabel as String: label,
                kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
            ]
            st = SecItemAdd(add as CFDictionary, nil)
        }
        #if DEBUG && targetEnvironment(simulator)
        if useMemory(st) {
            let c = SigningCertificate(id: x509.sha1, certificate: x509, chain: chain)
            memory[c.id] = (identity, c)
            return c
        }
        #endif
        guard st == errSecSuccess || st == errSecDuplicateItem else {
            throw UserFacingError(LF("Não foi possível guardar o certificado nas Chaves do iPhone (código {}).", st))
        }
        // a cadeia e os dados para mostrar a lista, num item separado
        let info: [String: Any] = ["der": Data(der).base64EncodedString(),
                                   "chain": chain.map { Data($0).base64EncodedString() },
                                   "systemProtected": systemProtected]
        let blob = try JSONSerialization.data(withJSONObject: info)
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                    kSecAttrService as String: service,
                                    kSecAttrAccount as String: x509.sha1]
        SecItemDelete(query as CFDictionary)
        var item = query
        item[kSecValueData as String] = blob
        item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        let st2 = SecItemAdd(item as CFDictionary, nil)
        guard st2 == errSecSuccess else {
            throw UserFacingError(LF("Não foi possível guardar o certificado (código {}).", st2))
        }
        return SigningCertificate(id: x509.sha1, certificate: x509, chain: chain, systemProtected: systemProtected)
    }

    /// No simulador (CI) não há código do aparelho nem quem toque no Face ID: a proteção do sistema
    /// travaria os testes à espera de alguém. No iPhone, sempre se tenta.
    static var protectedAddAllowed: Bool {
        #if targetEnvironment(simulator)
        return false
        #else
        return true
        #endif
    }

    /// Controle de acesso da chave: só neste aparelho, só com código definido, Face ID ou código a cada uso.
    static func keyAccessControl() -> SecAccessControl? {
        SecAccessControlCreateWithFlags(nil, kSecAttrAccessibleWhenPasscodeSetThisDeviceOnly, .userPresence, nil)
    }

    /// Guarda a chave (com controle de acesso) e o certificado em itens separados; as Chaves juntam os dois
    /// numa identidade pela chave pública.
    private static func addProtected(identity: SecIdentity, certificate: SecCertificate, label: String) -> OSStatus {
        var keyRef: SecKey?
        guard SecIdentityCopyPrivateKey(identity, &keyRef) == errSecSuccess, let key = keyRef,
              let access = keyAccessControl() else { return errSecParam }
        let keyItem: [String: Any] = [kSecClass as String: kSecClassKey,
                                      kSecValueRef as String: key,
                                      kSecAttrLabel as String: label,
                                      kSecAttrAccessControl as String: access]
        let st = SecItemAdd(keyItem as CFDictionary, nil)
        guard st == errSecSuccess else { return st }
        let certItem: [String: Any] = [kSecClass as String: kSecClassCertificate,
                                       kSecValueRef as String: certificate,
                                       kSecAttrLabel as String: label,
                                       kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly]
        let st2 = SecItemAdd(certItem as CFDictionary, nil)
        if st2 != errSecSuccess && st2 != errSecDuplicateItem {
            SecItemDelete([kSecClass as String: kSecClassKey, kSecValueRef as String: key] as CFDictionary)
            return st2
        }
        return errSecSuccess
    }

    private static func deleteKeyAndCertificate(identity: SecIdentity, certificate: SecCertificate) {
        var keyRef: SecKey?
        if SecIdentityCopyPrivateKey(identity, &keyRef) == errSecSuccess, let key = keyRef {
            SecItemDelete([kSecClass as String: kSecClassKey, kSecValueRef as String: key] as CFDictionary)
        }
        SecItemDelete([kSecClass as String: kSecClassCertificate, kSecValueRef as String: certificate] as CFDictionary)
    }

    static func parse(_ der: [UInt8]) throws -> X509Certificate {
        do { return try X509Certificate(der: der) } catch {
            throw UserFacingError(L("O certificado não pôde ser lido."))
        }
    }

    static func all() -> [SigningCertificate] {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                    kSecAttrService as String: service,
                                    kSecReturnAttributes as String: true,
                                    kSecReturnData as String: true,
                                    kSecMatchLimit as String: kSecMatchLimitAll]
        var out: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &out)
        #if DEBUG && targetEnvironment(simulator)
        if status == errSecMissingEntitlement { return memory.values.map { $0.cert }.sorted { $0.name < $1.name } }
        #endif
        guard status == errSecSuccess, let rows = out as? [[String: Any]] else { return [] }
        return rows.compactMap { row in
            guard let data = row[kSecValueData as String] as? Data,
                  let info = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let derB64 = info["der"] as? String, let der = Data(base64Encoded: derB64),
                  let x = try? X509Certificate(der: [UInt8](der)) else { return nil }
            let chain = (info["chain"] as? [String] ?? []).compactMap { Data(base64Encoded: $0) }.map { [UInt8]($0) }
            return SigningCertificate(id: x.sha1, certificate: x, chain: chain,
                                      systemProtected: info["systemProtected"] as? Bool ?? false)
        }
        .sorted { $0.name < $1.name }
    }

    /// A identidade (certificado + chave) nas Chaves. Com `context` já confirmado (Face ID ou código), a chave
    /// protegida é usada sem pedir de novo.
    static func identity(for cert: SigningCertificate, context: LAContext? = nil) -> SecIdentity? {
        #if DEBUG && targetEnvironment(simulator)
        if let m = memory[cert.id] { return m.identity }
        #endif
        var query: [String: Any] = [kSecClass as String: kSecClassIdentity,
                                    kSecReturnRef as String: true,
                                    kSecMatchLimit as String: kSecMatchLimitAll]
        if let context { query[kSecUseAuthenticationContext as String] = context }
        var out: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &out) == errSecSuccess, let list = out as? [Any] else { return nil }
        for any in list {
            let identity = any as! SecIdentity   // swiftlint:disable:this force_cast
            var c: SecCertificate?
            if SecIdentityCopyCertificate(identity, &c) == errSecSuccess, let c,
               [UInt8](SecCertificateCopyData(c) as Data) == cert.certificate.der {
                return identity
            }
        }
        return nil
    }

    static func remove(_ cert: SigningCertificate) {
        #if DEBUG && targetEnvironment(simulator)
        memory[cert.id] = nil
        #endif
        if let identity = identity(for: cert) {
            var keyRef: SecKey?
            let key = SecIdentityCopyPrivateKey(identity, &keyRef) == errSecSuccess ? keyRef : nil
            SecItemDelete([kSecClass as String: kSecClassIdentity, kSecValueRef as String: identity] as CFDictionary)
            if let key { SecItemDelete([kSecClass as String: kSecClassKey, kSecValueRef as String: key] as CFDictionary) }
            var c: SecCertificate?
            if SecIdentityCopyCertificate(identity, &c) == errSecSuccess, let c {
                SecItemDelete([kSecClass as String: kSecClassCertificate, kSecValueRef as String: c] as CFDictionary)
            }
        }
        SecItemDelete([kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                       kSecAttrAccount as String: cert.id] as CFDictionary)
    }

    /// Assina `data` com a chave do certificado (RSA PKCS#1 v1.5 ou ECDSA, SHA-256).
    static func signer(for cert: SigningCertificate, context: LAContext? = nil) throws -> ([UInt8]) throws -> [UInt8] {
        guard let identity = identity(for: cert, context: context) else {
            throw UserFacingError(L("A chave do certificado não está nas Chaves deste iPhone. Adicione o certificado de novo."))
        }
        var keyRef: SecKey?
        guard SecIdentityCopyPrivateKey(identity, &keyRef) == errSecSuccess, let key = keyRef else {
            throw UserFacingError(L("Não foi possível usar a chave do certificado."))
        }
        let algorithm: SecKeyAlgorithm = cert.certificate.isRSA ? .rsaSignatureMessagePKCS1v15SHA256
                                                                 : .ecdsaSignatureMessageX962SHA256
        return { message in
            var error: Unmanaged<CFError>?
            guard let sig = SecKeyCreateSignature(key, algorithm, Data(message) as CFData, &error) as Data? else {
                throw UserFacingError(LF("A assinatura falhou: {}.", error?.takeRetainedValue().localizedDescription ?? L("erro desconhecido")))
            }
            return [UInt8](sig)
        }
    }
}

/// Nível de proteção da assinatura de certificação (DocMDP, "P" na norma ISO 32000): o que ainda pode
/// entrar no PDF depois da primeira assinatura sem que ela deixe de valer.
enum ProtectionLevel: Int, CaseIterable, Identifiable {
    case noChanges = 1, forms = 2, comments = 3
    var id: Int { rawValue }
    static let standard = ProtectionLevel.forms

    var title: String {
        switch self {
        case .noChanges: return L("Nível 1: nenhuma mudança")
        case .forms: return L("Nível 2: novas assinaturas e preenchimento de campos")
        case .comments: return L("Nível 3: assinaturas, campos e comentários")
        }
    }

    var explanation: String {
        switch self {
        case .noChanges:
            return L("Depois de assinado, nada pode ser mudado e ninguém mais pode assinar: qualquer mudança invalida a assinatura. Serve para documento com um só signatário.")
        case .forms:
            return L("Outras pessoas ainda podem assinar e preencher campos de formulário sem invalidar a sua assinatura. Texto, páginas e anotações continuam travados. É o padrão do Prumo e o mais usado em contratos.")
        case .comments:
            return L("Além do nível 2, permite comentários e anotações (como destaques) feitos por outros leitores, sem invalidar a assinatura. O texto e as páginas continuam travados.")
        }
    }

    /// O padrão escolhido nos Ajustes.
    static var saved: ProtectionLevel {
        ProtectionLevel(rawValue: UserDefaults.standard.integer(forKey: "signLevel")) ?? .standard
    }

    enum Why: Equatable { case signed, fields(Int), standard }

    /// Nível a oferecer: PDF já assinado → o da primeira assinatura (não muda mais); PDF com mais de um
    /// campo de assinatura → 2, para os outros ainda poderem assinar; senão, o padrão do usuário.
    static func offered(for data: Data, preferred: ProtectionLevel) -> (level: ProtectionLevel?, why: Why) {
        guard let file = try? PDFFile(data) else { return (preferred, .standard) }
        if file.signatureCount > 0 { return (file.docMDPLevel.flatMap(ProtectionLevel.init(rawValue:)), .signed) }
        let n = file.signatureFieldCount
        if n > 1 { return (.forms, .fields(n)) }
        return (preferred, .standard)
    }
}

/// Onde e como a assinatura aparece.
struct SignOptions: Equatable {
    enum Page: String, CaseIterable, Identifiable {
        case last, first
        var id: String { rawValue }
        var label: String { self == .last ? L("Última página") : L("Primeira página") }
    }

    enum Position: String, CaseIterable, Identifiable {
        case bottomLeft, bottomRight, topRight
        var id: String { rawValue }
        var label: String {
            switch self {
            case .bottomLeft: return L("Embaixo, à esquerda")
            case .bottomRight: return L("Embaixo, à direita")
            case .topRight: return L("Em cima, à direita")
            }
        }
    }

    var stamp = true
    var page: Page = .last
    var position: Position = .bottomLeft
    /// Página escolhida (começando em 0). Sem ela, vale `page` (primeira ou última).
    var pageIndex: Int?
    /// Canto de cima à esquerda do carimbo, em fração da página como aparece (0 a 1). Sem ele, o canto de
    /// `position`, afastado dos carimbos que já estão na página.
    var spot: CGPoint?
    /// Guardar a página e a posição como padrão deste documento (DocMeta.stampSpot).
    var remember = false
    var reason = ""
    var level: ProtectionLevel = .standard
}

/// Página para o carimbo, como aparece na tela (em pontos), e os carimbos que já estão nela.
struct StampPage: Equatable {
    let index: Int
    let count: Int
    let size: CGSize
    let others: [CGRect]
}

/// Assinatura digital PAdES (o mesmo formato do Prumo para Windows e do Adobe Acrobat):
/// SubFilter ETSI.CAdES.detached; a primeira assinatura é de certificação (DocMDP, nível 1, 2 ou 3); as seguintes travam o próprio campo (FieldMDP). O verificador do ITI exige DocMDP
/// ou FieldMDP. Gravada como atualização incremental: o que já estava no arquivo não muda.
enum PDFSigner {
    static let nameTemplate = "{} - assinado"   // i18n: no idioma do app, como no Windows
    static let reserved = 20_000          // bytes reservados para a assinatura CMS
    static let stampSize = CGSize(width: 230, height: 72)
    static let stampPadX: CGFloat = 6
    static let stampPadY: CGFloat = 4
    static let stampGap: CGFloat = 6
    /// Verificador oficial do ITI. Só entra no carimbo com certificado ICP-Brasil: o VALIDAR não reconhece outros
    /// certificados como confiáveis.
    static let verifySite = "validar.iti.gov.br"

    struct Prepared {
        var bytes: [UInt8]
        let contentsStart: Int      // posição do "<" de /Contents
        let contentsEnd: Int        // posição depois do ">"
        var page = 0                // página do carimbo (começando em 0)
        var spot: CGPoint?          // posição do carimbo (fração da página); nil: sem carimbo
    }

    /// Resultado da assinatura: o PDF assinado e onde ficou o carimbo.
    struct Signed {
        let data: Data
        let page: Int
        let spot: CGPoint?
    }

    static func signatureCount(_ data: Data) -> Int { (try? PDFFile(data))?.signatureCount ?? 0 }

    /// Assina e devolve o PDF assinado.
    static func sign(_ data: Data, certificate: SigningCertificate, options: SignOptions, date: Date = Date(),
                     sign: ([UInt8]) throws -> [UInt8]) throws -> Data {
        try signPlaced(data, certificate: certificate, options: options, date: date, sign: sign).data
    }

    /// Assina e devolve o PDF assinado com a página e a posição do carimbo.
    static func signPlaced(_ data: Data, certificate: SigningCertificate, options: SignOptions, date: Date = Date(),
                           sign: ([UInt8]) throws -> [UInt8]) throws -> Signed {
        var prepared = try prepare(data, certificate: certificate, options: options, date: date)
        let b = prepared.bytes
        var digest = SHA256()
        digest.update(data: b[0..<prepared.contentsStart])
        digest.update(data: b[prepared.contentsEnd..<b.count])
        let cms = try CMS.build(digest: Array(digest.finalize()), certificate: certificate.certificate,
                                chain: certificate.chain, sign: sign)
        let hex = Array(cms.map { String(format: "%02X", $0) }.joined().utf8)
        let room = prepared.contentsEnd - prepared.contentsStart - 2
        guard hex.count <= room else { throw UserFacingError(L("A assinatura ficou maior que o espaço reservado.")) }
        for (k, c) in hex.enumerated() { prepared.bytes[prepared.contentsStart + 1 + k] = c }
        guard PDFDocument(data: Data(prepared.bytes)) != nil else {
            throw UserFacingError(L("O PDF assinado não pôde ser conferido; nada foi alterado."))
        }
        return Signed(data: Data(prepared.bytes), page: prepared.page, spot: prepared.spot)
    }

    /// Monta a atualização incremental com o espaço da assinatura e o /ByteRange já preenchido.
    static func prepare(_ data: Data, certificate: SigningCertificate, options: SignOptions, date: Date) throws -> Prepared {
        let file: PDFFile
        do { file = try PDFFile(data) } catch {
            throw UserFacingError(L("A estrutura deste PDF não pôde ser lida para assinar."))
        }
        guard !file.isEncrypted else {
            throw UserFacingError(L("PDF com senha não pode ser assinado. Remova a senha antes."))
        }
        if file.docMDPLevel == 1 {
            throw UserFacingError(L("A primeira assinatura deste PDF não permite mais nenhuma mudança, nem novas assinaturas."))
        }
        guard let rootRef = file.rootRef, var catalog = file.catalog else {
            throw UserFacingError(L("PDF sem catálogo."))
        }
        let pages = file.pageRefs()
        guard !pages.isEmpty else { throw UserFacingError(L("PDF sem páginas.")) }
        let existing = file.signatureCount
        let names = Set(file.fields().compactMap { f -> String? in
            if case .string(let s)? = f["T"] { return PDFText.decode(s) }
            return nil
        })
        var index = existing + 1
        while names.contains("Assinatura\(index)") { index += 1 }
        let certify = existing == 0

        var up = PDFIncrementalUpdate(file)
        let sigNum = up.reserve()
        let fieldNum = up.reserve()
        let pageIndex = resolvedPage(options, count: pages.count)
        let pageRef = pages[pageIndex]
        guard var pageDict = (try? file.object(pageRef.0))?.dictValue else { throw UserFacingError(L("Página inválida.")) }

        // carimbo visível (opcional)
        var rect = "[0 0 0 0]"
        var ap = ""
        var placedSpot: CGPoint?
        if options.stamp {
            let (crop, rot) = geometry(file, pageDict)
            let sp = stampPage(file, pageDict, index: pageIndex, count: pages.count)
            let spot = clamp(sp, options.spot ?? suggestSpot(sp, spot: nil, position: options.position))
            placedSpot = spot
            let r = stampRect(crop: crop, rotation: rot, displayOrigin: CGPoint(x: spot.x * sp.size.width, y: spot.y * sp.size.height))
            rect = "[\(f(r.minX)) \(f(r.minY)) \(f(r.maxX)) \(f(r.maxY))]"
            let fontNum = up.reserve()
            let apNum = up.reserve()
            up.set(fontNum, "<</Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding>>")
            let content = stampContent(name: certificate.name, date: date, serial: certificate.certificate.serialHex,
                                       icp: certificate.certificate.isICPBrasil)
            let w = Double(stampSize.width), h = Double(stampSize.height)
            let matrix: String
            switch rot {
            case 90: matrix = "/Matrix [0 1 -1 0 0 0] "
            case 180: matrix = "/Matrix [-1 0 0 -1 0 0] "
            case 270: matrix = "/Matrix [0 -1 1 0 0 0] "
            default: matrix = ""
            }
            up.set(apNum, Array("<</Type /XObject /Subtype /Form /BBox [0 0 \(f(w)) \(f(h))] \(matrix)/Resources <</Font <</F1 \(fontNum) 0 R>>>> /Length \(content.count)>>\nstream\n".utf8)
                + content + Array("\nendstream".utf8))
            ap = " /AP <</N \(apNum) 0 R>>"
        }

        // dicionário da assinatura, com espaço reservado para o CMS
        let reference: String
        if certify {
            reference = "/Reference [<</Type /SigRef /TransformMethod /DocMDP /TransformParams <</Type /TransformParams /P \(options.level.rawValue) /V /1.2>>>>]"
        } else {
            // trava só o próprio campo: travar todos (/All) faria uma terceira assinatura contar como
            // mudança proibida nesta
            reference = "/Reference [<</Type /SigRef /TransformMethod /FieldMDP /TransformParams <</Type /TransformParams /Action /Include /Fields [(Assinatura\(index))] /V /1.2>> /Data \(rootRef.0) \(rootRef.1) R>>]"
        }
        var sig = "<</Type /Sig /Filter /Adobe.PPKLite /SubFilter /ETSI.CAdES.detached "
        sig += "/ByteRange [0 BYTERANGE_1 BYTERANGE_2 BYTERANGE_3] "
        sig += "/Contents <" + String(repeating: "0", count: reserved * 2) + "> "
        sig += "/M (\(pdfDate(date))) /Name \(PDFWriter.text(certificate.name)) "
        if !options.reason.isEmpty { sig += "/Reason \(PDFWriter.text(options.reason)) " }
        sig += reference + ">>"
        up.set(sigNum, sig)

        // campo de assinatura (também é a anotação na página)
        let lock = certify ? "" : " /Lock <</Type /SigFieldLock /Action /Include /Fields [(Assinatura\(index))]>>"
        up.set(fieldNum, "<</Type /Annot /Subtype /Widget /FT /Sig /T (Assinatura\(index)) /V \(sigNum) 0 R /F 132 /Rect \(rect) /P \(pageRef.0) \(pageRef.1) R\(ap)\(lock)>>")

        // a página passa a listar o campo em /Annots
        let fieldRef = PDFObject.ref(fieldNum, 0)
        if let annots = pageDict["Annots"], case .ref(let an, let ag) = annots {
            var list = file.resolve(annots)?.arrayValue ?? []
            list.append(fieldRef)
            up.set(an, gen: ag, PDFWriter.write(.array(list)))
        } else {
            var list = pageDict["Annots"]?.arrayValue ?? []
            list.append(fieldRef)
            pageDict["Annots"] = .array(list)
            up.set(pageRef.0, gen: pageRef.1, PDFWriter.dict(pageDict))
        }

        // formulário (AcroForm) com o campo novo e /SigFlags 3
        var acroRef: (Int, Int)?
        var acro = PDFDict()
        if let a = catalog["AcroForm"] {
            if case .ref(let n, let g) = a { acroRef = (n, g) }
            acro = file.resolve(a)?.dictValue ?? PDFDict()
        }
        if let fields = acro["Fields"], case .ref(let fnum, let fgen) = fields {
            var list = file.resolve(fields)?.arrayValue ?? []
            list.append(fieldRef)
            up.set(fnum, gen: fgen, PDFWriter.write(.array(list)))
        } else {
            var list = acro["Fields"]?.arrayValue ?? []
            list.append(fieldRef)
            acro["Fields"] = .array(list)
        }
        acro["SigFlags"] = .number("3")
        if let ar = acroRef {
            up.set(ar.0, gen: ar.1, PDFWriter.dict(acro))
        } else {
            catalog["AcroForm"] = .dict(acro)
        }
        if certify {
            var perms = file.resolve(catalog["Perms"])?.dictValue ?? PDFDict()
            perms["DocMDP"] = .ref(sigNum, 0)
            catalog["Perms"] = .dict(perms)
        }
        up.set(rootRef.0, gen: rootRef.1, PDFWriter.dict(catalog))

        // grava e preenche o /ByteRange
        var out = up.output()
        guard let sigStart = find(out, "/ByteRange [0 BYTERANGE_1", from: file.bytes.count),
              let open = find(out, "/Contents <", from: sigStart) else {
            throw UserFacingError(L("Falha ao montar a assinatura."))
        }
        let contentsStart = open + 10
        let contentsEnd = contentsStart + 2 + reserved * 2
        let placeholder = "BYTERANGE_1 BYTERANGE_2 BYTERANGE_3"
        let values = [contentsStart, contentsEnd, out.count - contentsEnd]
        var filled = values.map { String($0) }.joined(separator: " ")
        guard filled.count <= placeholder.count else { throw UserFacingError(L("PDF grande demais para assinar.")) }
        filled += String(repeating: " ", count: placeholder.count - filled.count)
        let at = sigStart + "/ByteRange [0 ".count
        for (k, c) in filled.utf8.enumerated() { out[at + k] = c }
        return Prepared(bytes: out, contentsStart: contentsStart, contentsEnd: contentsEnd, page: pageIndex, spot: placedSpot)
    }

    // MARK: auxiliares

    private static func f(_ v: Double) -> String { String(format: "%.2f", v) }
    private static func f(_ v: CGFloat) -> String { f(Double(v)) }

    private static func find(_ b: [UInt8], _ s: String, from: Int) -> Int? {
        let u = Array(s.utf8)
        var k = max(0, from)
        while k + u.count <= b.count {
            if b[k] == u[0], Array(b[k..<k + u.count]) == u { return k }
            k += 1
        }
        return nil
    }

    private static func box(_ file: PDFFile, _ page: PDFDict, _ key: String) -> CGRect? {
        guard let a = file.inherited(key, page: page)?.arrayValue, a.count >= 4 else { return nil }
        let v = a.compactMap { file.resolve($0)?.doubleValue }
        guard v.count >= 4 else { return nil }
        return CGRect(x: min(v[0], v[2]), y: min(v[1], v[3]), width: abs(v[2] - v[0]), height: abs(v[3] - v[1]))
    }

    // MARK: lugar do carimbo

    private static func resolvedPage(_ o: SignOptions, count: Int) -> Int {
        if let i = o.pageIndex { return min(max(0, i), max(0, count - 1)) }
        return o.page == .first ? 0 : max(0, count - 1)
    }

    private static func geometry(_ file: PDFFile, _ page: PDFDict) -> (CGRect, Int) {
        let crop = box(file, page, "CropBox") ?? box(file, page, "MediaBox") ?? CGRect(x: 0, y: 0, width: 595, height: 842)
        let rot = ((file.inherited("Rotate", page: page)?.intValue ?? 0) % 360 + 360) % 360
        return (crop, rot)
    }

    /// Ponto no espaço do PDF → página como aparece (origem no alto à esquerda). Inverso de PageTools.displayToUser.
    static func userToDisplay(crop: CGRect, rotation: Int, x: CGFloat, y: CGFloat) -> CGPoint {
        let x0 = crop.minX, y0 = crop.minY, x1 = crop.maxX, y1 = crop.maxY
        switch PDFOps.normalized(rotation) {
        case 90: return CGPoint(x: y - y0, y: x - x0)
        case 180: return CGPoint(x: x1 - x, y: y - y0)
        case 270: return CGPoint(x: y1 - y, y: x1 - x)
        default: return CGPoint(x: x - x0, y: y1 - y)
        }
    }

    private static func stampPage(_ file: PDFFile, _ page: PDFDict, index: Int, count: Int) -> StampPage {
        let (crop, rot) = geometry(file, page)
        let size = rot % 180 == 0 ? crop.size : CGSize(width: crop.height, height: crop.width)
        var others: [CGRect] = []
        for a in file.resolve(page["Annots"])?.arrayValue ?? [] {
            guard let d = file.resolve(a)?.dictValue else { continue }
            let ft = d["FT"]?.nameValue ?? file.resolve(d["Parent"])?.dictValue?["FT"]?.nameValue
            guard ft == "Sig", let r = file.resolve(d["Rect"])?.arrayValue, r.count >= 4 else { continue }
            let v = r.compactMap { file.resolve($0)?.doubleValue }.map { CGFloat($0) }
            guard v.count >= 4, abs(v[2] - v[0]) >= 1, abs(v[3] - v[1]) >= 1 else { continue }
            let p = userToDisplay(crop: crop, rotation: rot, x: v[0], y: v[1])
            let q = userToDisplay(crop: crop, rotation: rot, x: v[2], y: v[3])
            others.append(CGRect(x: min(p.x, q.x), y: min(p.y, q.y), width: abs(p.x - q.x), height: abs(p.y - q.y)))
        }
        return StampPage(index: index, count: count, size: size, others: others)
    }

    /// A página `index` (nil: a última) como aparece, com os carimbos que já estão nela. nil se o PDF não abre.
    static func stampPage(_ data: Data, index: Int?) -> StampPage? {
        guard let file = try? PDFFile(data) else { return nil }
        let pages = file.pageRefs()
        guard !pages.isEmpty else { return nil }
        let i = min(max(0, index ?? pages.count - 1), pages.count - 1)
        guard let dict = (try? file.object(pages[i].0))?.dictValue else { return nil }
        return stampPage(file, dict, index: i, count: pages.count)
    }

    /// O carimbo inteiro dentro da página (posição em fração da página).
    static func clamp(_ p: StampPage, _ spot: CGPoint) -> CGPoint {
        guard p.size.width > 0, p.size.height > 0 else { return .zero }
        let x = min(max(0, spot.x * p.size.width), max(0, p.size.width - stampSize.width))
        let y = min(max(0, spot.y * p.size.height), max(0, p.size.height - stampSize.height))
        return CGPoint(x: x / p.size.width, y: y / p.size.height)
    }

    private static func cornerSpot(_ p: StampPage, _ position: SignOptions.Position) -> CGPoint {
        let w = p.size.width, h = p.size.height, sw = stampSize.width, sh = stampSize.height
        let pt: CGPoint
        switch position {
        case .bottomRight: pt = CGPoint(x: w - 36 - sw, y: h - 28 - sh)
        case .topRight: pt = CGPoint(x: w - 36 - sw, y: 28)
        case .bottomLeft: pt = CGPoint(x: 36, y: h - 28 - sh)
        }
        return CGPoint(x: pt.x / max(w, 1), y: pt.y / max(h, 1))
    }

    static func stampDisplayRect(_ p: StampPage, _ spot: CGPoint) -> CGRect {
        let s = clamp(p, spot)
        return CGRect(x: s.x * p.size.width, y: s.y * p.size.height, width: stampSize.width, height: stampSize.height)
    }

    /// O carimbo nesta posição fica em cima de outro?
    static func overlaps(_ p: StampPage, _ spot: CGPoint) -> Bool {
        let r = stampDisplayRect(p, spot)
        return p.others.contains { other in
            let i = other.intersection(r)
            return !i.isNull && i.width > 0.01 && i.height > 0.01
        }
    }

    /// Posição inicial: a escolhida (`spot`) ou o canto de `position`, afastada dos carimbos que já estão na
    /// página (sobe, se estiver na metade de baixo; desce, se na de cima). Igual ao Prumo para Windows.
    static func suggestSpot(_ p: StampPage, spot: CGPoint?, position: SignOptions.Position) -> CGPoint {
        guard p.size.width > 0, p.size.height > 0 else { return .zero }
        let start = clamp(p, spot ?? cornerSpot(p, position))
        let x = start.x * p.size.width, y = start.y * p.size.height
        let step = stampSize.height + stampGap
        let first: CGFloat = y + stampSize.height / 2 > p.size.height / 2 ? -step : step
        for direction in [first, -first] {
            var cy = y
            while cy >= 0, cy <= max(0, p.size.height - stampSize.height) {
                let candidate = CGPoint(x: x / p.size.width, y: cy / p.size.height)
                if !overlaps(p, candidate) { return candidate }
                cy += direction
            }
        }
        return start
    }

    /// Retângulo do carimbo no espaço do PDF, a partir do canto de cima à esquerda na página como aparece.
    static func stampRect(crop: CGRect, rotation: Int, displayOrigin o: CGPoint) -> CGRect {
        let sw = stampSize.width, sh = stampSize.height
        let a = PageTools.displayToUser(crop: crop, rotation: rotation, x: o.x, y: o.y)
        let b = PageTools.displayToUser(crop: crop, rotation: rotation, x: o.x + sw, y: o.y + sh)
        return CGRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(b.x - a.x), height: abs(b.y - a.y))
    }

    static func pdfDate(_ d: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyyMMddHHmmss"
        let offset = TimeZone.current.secondsFromGMT(for: d)
        let sign = offset >= 0 ? "+" : "-"
        let hh = abs(offset) / 3600, mm = (abs(offset) % 3600) / 60
        return "D:" + f.string(from: d) + String(format: "%@%02d'%02d'", sign, hh, mm)
    }

    /// Largura de um texto em Helvetica, no corpo `size`.
    static func textWidth(_ text: String, size: CGFloat) -> CGFloat {
        let font = CTFontCreateWithName("Helvetica" as CFString, size, nil)
        let attr = NSAttributedString(string: text, attributes: [NSAttributedString.Key(kCTFontAttributeName as String): font])
        return CGFloat(CTLineGetTypographicBounds(CTLineCreateWithAttributedString(attr as CFAttributedString), nil, nil, nil))
    }

    /// Quebra o texto em linhas de até `width`, sem cortar palavras (palavra maior que a linha é partida).
    static func wrap(_ text: String, size: CGFloat, width: CGFloat) -> [String] {
        var lines: [String] = []
        var cur = ""
        for word in text.split(separator: " ").map(String.init) {
            var w = word
            while textWidth(w, size: size) > width, w.count > 1 {
                var cut = w.count - 1
                while cut > 1, textWidth(String(w.prefix(cut)), size: size) > width { cut -= 1 }
                if !cur.isEmpty { lines.append(cur); cur = "" }
                lines.append(String(w.prefix(cut)))
                w = String(w.dropFirst(cut))
            }
            let tryLine = cur.isEmpty ? w : cur + " " + w
            if textWidth(tryLine, size: size) <= width { cur = tryLine } else { lines.append(cur); cur = w }
        }
        if !cur.isEmpty { lines.append(cur) }
        return lines
    }

    /// Corpo da letra, entrelinha e linhas do carimbo: "Assinado digitalmente por", o nome (até duas linhas), a
    /// data, o número de série do certificado e, com certificado ICP-Brasil, "Verificável em: validar.iti.gov.br".
    /// Nome longo (comum em maiúsculas na ICP-Brasil) reduz a letra até caber; nada é comprimido, e o número de
    /// série nunca é cortado (quebra de linha, se precisar).
    static func stampLayout(name: String, dateText: String, serial: String = "", icp: Bool = false)
        -> (size: CGFloat, lead: CGFloat, lines: [String]) {
        let innerW = stampSize.width - 2 * stampPadX
        let innerH = stampSize.height - 2 * stampPadY
        let title = LD("Assinado digitalmente por")
        let serialLine = serial.isEmpty ? "" : LDF("Nº de série do certificado: {}", serial)
        let verifyLine = icp ? LDF("Verificável em: {}", verifySite) : ""
        func build(_ size: CGFloat, _ nameLines: [String]) -> [String] {
            var lines = [title] + nameLines + [dateText]
            if !serialLine.isEmpty { lines += wrap(serialLine, size: size, width: innerW) }
            if !verifyLine.isEmpty { lines.append(verifyLine) }
            return lines
        }
        var last: (CGFloat, CGFloat, [String]) = (6, 7.5, build(6, [name]))
        for size: CGFloat in [9, 8, 7, 6] {
            let lead = size * 1.25
            var nameLines = wrap(name, size: size, width: innerW)
            if nameLines.count > 2 && size > 6 { last = (size, lead, build(size, nameLines)); continue }
            if nameLines.count > 2 {
                nameLines = Array(nameLines.prefix(2))
                nameLines[1] = String(nameLines[1].dropLast()) + "…"
            }
            let lines = build(size, nameLines)
            last = (size, lead, lines)
            if CGFloat(lines.count) * lead <= innerH, lines.allSatisfy({ textWidth($0, size: size) <= innerW }) { return last }
        }
        return last
    }

    /// Data do carimbo no idioma dos textos gravados no PDF ("em 07/12/2026 19:49:00").
    static func stampDateText(_ date: Date) -> String {
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.dateFormat = AppLanguages.stampDateFormat
        return LDF("em {}", df.string(from: date))
    }

    /// Texto do carimbo (ver stampLayout).
    static func stampContent(name: String, date: Date, serial: String = "", icp: Bool = false) -> [UInt8] {
        let h = Double(stampSize.height), w = Double(stampSize.width)
        let layout = stampLayout(name: name, dateText: stampDateText(date), serial: serial, icp: icp)
        let total = Double(layout.lines.count) * Double(layout.lead)
        var y = (h + total) / 2 - Double(layout.lead) * 0.8
        var out = Array("q 0.16 0.47 0.96 RG 0.8 w 0.5 0.5 \(f(w - 1)) \(f(h - 1)) re S Q\nBT 0.15 0.15 0.15 rg /F1 \(f(Double(layout.size))) Tf\n".utf8)
        for line in layout.lines {
            out += Array("1 0 0 1 \(f(Double(stampPadX))) \(f(y)) Tm ".utf8) + winAnsi(line) + Array(" Tj\n".utf8)
            y -= Double(layout.lead)
        }
        out += Array("ET".utf8)
        return out
    }

    /// Texto em WinAnsi (o da fonte Helvetica padrão), com os escapes do PDF.
    static func winAnsi(_ s: String) -> [UInt8] {
        let bytes = [UInt8](s.data(using: .windowsCP1252, allowLossyConversion: true) ?? Data(s.utf8))
        var out: [UInt8] = [UInt8(ascii: "(")]
        for b in bytes {
            if b == UInt8(ascii: "(") || b == UInt8(ascii: ")") || b == UInt8(ascii: "\\") {
                out += [UInt8(ascii: "\\"), b]
            } else if b < 32 || b > 126 {
                out += Array(String(format: "\\%03o", b).utf8)
            } else {
                out.append(b)
            }
        }
        out.append(UInt8(ascii: ")"))
        return out
    }
}

/// Textos do PDF: UTF-16 (com FE FF no começo) ou PDFDocEncoding (na prática, Latin-1).
enum PDFText {
    static func decode(_ b: [UInt8]) -> String {
        if b.count >= 2, b[0] == 0xFE, b[1] == 0xFF {
            var units: [UInt16] = []
            var i = 2
            while i + 1 < b.count {
                units.append(UInt16(b[i]) << 8 | UInt16(b[i + 1]))
                i += 2
            }
            return String(utf16CodeUnits: units, count: units.count)
        }
        return String(bytes: b, encoding: .isoLatin1) ?? String(decoding: b, as: UTF8.self)
    }
}

extension Library {
    /// Assina um PDF da biblioteca. Sem assinatura: cria "Nome - assinado.pdf" (o original continua
    /// editável). Já assinado: acrescenta a nova assinatura no próprio arquivo. Devolve o PDF assinado.
    func sign(_ item: PDFItem, with cert: SigningCertificate, options: SignOptions) async throws -> PDFItem {
        guard item.meta.locked != true else {
            throw UserFacingError(L("PDF com senha não pode ser assinado. Remova a senha antes."))
        }
        let signer = try CertificateStore.signer(for: cert, context: SignConfirmation.lastContext)
        let url = item.url
        let original = try Data(contentsOf: url)
        let already = PDFSigner.signatureCount(original) > 0
        let placed: PDFSigner.Signed = try await Task.detached(priority: .userInitiated) {
            do {
                return try PDFSigner.signPlaced(original, certificate: cert, options: options, sign: signer)
            } catch let e as UserFacingError where !already && e.message.contains("estrutura") {
                // estrutura que o Prumo não lê: regrava o PDF (é uma cópia nova) e assina
                guard let doc = PDFDocument(data: original), let clean = doc.dataRepresentation() else { throw e }
                return try PDFSigner.signPlaced(clean, certificate: cert, options: options, sign: signer)
            }
        }.value
        let signed = placed.data
        let count = PDFSigner.signatureCount(signed)
        // padrão do documento (página e posição do carimbo): vale para o PDF assinado e para o original
        let spot: [Double]? = options.remember ? placed.spot.map {
            [Double(placed.page), (Double($0.x) * 10_000).rounded() / 10_000, (Double($0.y) * 10_000).rounded() / 10_000]
        } : nil
        if already {
            try await replaceContents(item, with: signed, keepReview: true)
            markSigned(item.id, count: count)
            if options.stamp { setStampSpot(item.id, spot) }
            return self.item(id: item.id) ?? item
        }
        let result = try save(newData: signed, name: LF(PDFSigner.nameTemplate, item.name), folder: item.folder) {
            $0.signed = count
            if options.stamp { $0.stampSpot = spot }
        }
        if options.stamp { setStampSpot(item.id, spot) }
        return self.item(id: result.id) ?? result
    }
}

extension DocMeta {
    /// Página (começando em 0) e posição do carimbo guardadas como padrão deste documento.
    var documentStampSpot: (page: Int, spot: CGPoint)? {
        guard let v = stampSpot, v.count == 3, v[0] >= 0, (0...1).contains(v[1]), (0...1).contains(v[2]) else { return nil }
        return (Int(v[0]), CGPoint(x: v[1], y: v[2]))
    }
}

/// Face ID ou código do iPhone antes de usar a chave do certificado. Com a chave protegida pelo iOS, o mesmo
/// contexto vai para as Chaves: a confirmação vale para a assinatura, sem pedir duas vezes.
enum SignConfirmation {
    @MainActor static var lastContext: LAContext?

    @MainActor
    static func confirm() async -> Bool {
        let ctx = LAContext()
        ctx.localizedReason = L("Confirme para assinar o PDF com o seu certificado")
        lastContext = nil
        var err: NSError?
        guard ctx.canEvaluatePolicy(.deviceOwnerAuthentication, error: &err) else { return true }
        let ok = (try? await ctx.evaluatePolicy(.deviceOwnerAuthentication,
                                                localizedReason: L("Confirme para assinar o PDF com o seu certificado"))) ?? false
        if ok { lastContext = ctx }
        return ok
    }
}
