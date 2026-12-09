import Foundation
import LocalAuthentication
import Security

/// O cofre aberto neste aparelho e as cópias de trabalho decifradas.
///
/// O leitor, o OCR, a assinatura e as outras ferramentas abrem PDFs por um endereço de arquivo. Com o cofre, o
/// arquivo da biblioteca é um `.prumo` cifrado; `PDFItem.url` aponta para uma cópia decifrada, feita na hora
/// em que alguém pede o endereço. As cópias de trabalho:
/// - ficam só dentro do Prumo (Application Support › PrumoPDF › Cofre aberto), nunca na pasta da biblioteca
///   (que pode estar na nuvem) nem no backup do iPhone;
/// - são gravadas com a proteção "completa" de arquivos do iOS (ilegíveis com o iPhone bloqueado);
/// - são apagadas ao trancar o cofre, ao abrir o app e ao desligar o cofre.
/// Toda gravação passa pela Library, que cifra de novo e grava o `.prumo`.
final class VaultWorkspace: @unchecked Sendable {
    static let shared = VaultWorkspace()

    private let lock = NSLock()
    private var current: PrumoVault?
    private var stamps: [String: String] = [:]
    private(set) var dir: URL = FileManager.default.temporaryDirectory.appendingPathComponent("PrumoCofre", isDirectory: true)

    var vault: PrumoVault? {
        lock.lock(); defer { lock.unlock() }
        return current
    }

    /// O cofre aberto, se houver e estiver destrancado.
    var unlocked: PrumoVault? {
        let v = vault
        return v?.isUnlocked == true ? v : nil
    }

    func configure(dir: URL) {
        lock.lock()
        self.dir = dir
        lock.unlock()
        wipe()
    }

    func set(_ v: PrumoVault?) {
        lock.lock()
        if let old = current, old !== v { old.lockNow() }
        current = v
        lock.unlock()
        if v == nil { wipe() }
    }

    /// Endereço da cópia de trabalho de um documento (pasta por id: dois PDFs com o mesmo nome não se misturam).
    func workURL(id: String, name: String) -> URL {
        let safe = name.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
        let folder = DocID.isValid(id) ? id : "x" + String(id.hashValue.magnitude)
        return dir.appendingPathComponent(folder, isDirectory: true).appendingPathComponent("\(safe).pdf")
    }

    private var sources: [String: URL] = [:]

    /// Liga a cópia de trabalho ao `.prumo` (a Library faz isso a cada leitura da pasta), para quem só tem o
    /// endereço (miniaturas, em segundo plano) poder pedir a cópia com `ensure(work:)`.
    func register(work: URL, sealed: URL) {
        lock.lock(); defer { lock.unlock() }
        sources[work.path] = sealed
    }

    /// Faz a cópia decifrada, se o endereço for de uma cópia de trabalho conhecida. Devolve o mesmo endereço.
    @discardableResult
    func ensure(work: URL) -> URL {
        lock.lock()
        let sealed = sources[work.path]
        lock.unlock()
        guard let sealed else { return work }
        return materialize(sealed: sealed, work: work)
    }

    private static func stamp(_ url: URL) -> String? {
        guard let a = try? FileManager.default.attributesOfItem(atPath: url.path) else { return nil }
        let size = (a[.size] as? NSNumber)?.int64Value ?? -1
        let date = (a[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        return "\(size)-\(date)"
    }

    /// Garante a cópia decifrada de `sealed` em `work` (refaz se o `.prumo` mudou). Com o cofre trancado ou o
    /// arquivo danificado, devolve o endereço sem arquivo: quem abrir recebe "não foi possível abrir".
    @discardableResult
    func materialize(sealed: URL, work: URL) -> URL {
        lock.lock()
        defer { lock.unlock() }
        guard let v = current, v.isUnlocked, let stamp = Self.stamp(sealed) else { return work }
        let fm = FileManager.default
        if stamps[work.path] == stamp, fm.fileExists(atPath: work.path) { return work }
        guard let blob = try? Data(contentsOf: sealed), let opened = try? v.open(blob) else {
            try? fm.removeItem(at: work)
            stamps[work.path] = nil
            return work
        }
        writeWork(opened.data, to: work)
        guard v.isUnlocked else {                  // trancou enquanto decifrava: a cópia não fica
            try? fm.removeItem(at: work)
            return work
        }
        stamps[work.path] = stamp
        return work
    }

    /// Depois que a Library grava o `.prumo`: a cópia de trabalho passa a ter o conteúdo novo.
    func refresh(work: URL, data: Data, sealed: URL) {
        lock.lock()
        defer { lock.unlock() }
        writeWork(data, to: work)
        stamps[work.path] = Self.stamp(sealed)
    }

    private func writeWork(_ data: Data, to work: URL) {
        let fm = FileManager.default
        try? fm.createDirectory(at: work.deletingLastPathComponent(), withIntermediateDirectories: true,
                                attributes: Self.protection)
        #if os(iOS)
        try? data.write(to: work, options: [.atomic, .completeFileProtection])
        #else
        try? data.write(to: work, options: [.atomic])
        #endif
        var u = work
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? u.setResourceValues(values)
    }

    static var protection: [FileAttributeKey: Any]? {
        #if os(iOS)
        return [.protectionKey: FileProtectionType.complete]
        #else
        return nil
        #endif
    }

    func forget(id: String) {
        guard DocID.isValid(id) else { return }
        lock.lock()
        defer { lock.unlock() }
        let folder = dir.appendingPathComponent(id, isDirectory: true)
        stamps = stamps.filter { !$0.key.hasPrefix(folder.path + "/") }
        try? FileManager.default.removeItem(at: folder)
    }

    /// Apaga todas as cópias de trabalho.
    func wipe() {
        lock.lock()
        defer { lock.unlock() }
        stamps.removeAll()
        sources.removeAll()
        try? FileManager.default.removeItem(at: dir)
    }
}

/// A chave-mestra guardada neste iPhone para destravar o cofre com Face ID ou Touch ID. Fica nas Chaves do iPhone,
/// só neste aparelho (não vai para o backup nem para as Chaves do iCloud), e o próprio iOS exige a biometria a cada
/// uso. Só a biometria cadastrada hoje vale (`biometryCurrentSet`): o código do iPhone NÃO abre o cofre (quem viu
/// alguém digitar o código e pegou o iPhone não chega aos documentos), e cadastrar outro rosto ou dedo invalida a
/// chave (a senha do cofre volta a ser pedida). Se o código do iPhone for removido, o iOS apaga a chave.
enum VaultDeviceKey {
    private static let service = "br.com.prumopdf.cofre"

    static var biometryAvailable: Bool {
        LAContext().canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil)
    }

    static func has(_ vaultID: String) -> Bool {
        let ctx = LAContext()
        ctx.interactionNotAllowed = true          // só confere se existe; não pede Face ID
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                kSecAttrService as String: service,
                                kSecAttrAccount as String: vaultID,
                                kSecUseAuthenticationContext as String: ctx]
        let st = SecItemCopyMatching(q as CFDictionary, nil)
        return st == errSecSuccess || st == errSecInteractionNotAllowed
    }

    static func save(_ master: Data, vaultID: String) -> Bool {
        remove(vaultID)
        guard let access = SecAccessControlCreateWithFlags(nil, kSecAttrAccessibleWhenPasscodeSetThisDeviceOnly,
                                                           .biometryCurrentSet, nil) else { return false }
        let item: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                   kSecAttrService as String: service,
                                   kSecAttrAccount as String: vaultID,
                                   kSecValueData as String: master,
                                   kSecAttrAccessControl as String: access]
        return SecItemAdd(item as CFDictionary, nil) == errSecSuccess
    }

    /// Pede Face ID (ou o código) e devolve a chave-mestra. nil se o usuário cancelou ou não há chave.
    static func load(_ vaultID: String, reason: String) -> Data? {
        let ctx = LAContext()
        ctx.localizedReason = reason
        ctx.localizedCancelTitle = L("Usar a senha")
        ctx.localizedFallbackTitle = ""            // sem "Digitar código": o código do iPhone não abre o cofre
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                kSecAttrService as String: service,
                                kSecAttrAccount as String: vaultID,
                                kSecReturnData as String: true,
                                kSecUseAuthenticationContext as String: ctx]
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess else { return nil }
        return out as? Data
    }

    static func remove(_ vaultID: String) {
        SecItemDelete([kSecClass as String: kSecClassGenericPassword,
                       kSecAttrService as String: service,
                       kSecAttrAccount as String: vaultID] as CFDictionary)
    }

    static func removeAll() {
        SecItemDelete([kSecClass as String: kSecClassGenericPassword,
                       kSecAttrService as String: service] as CFDictionary)
    }
}
