import CArgon2
import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

/// Cofre do Prumo: a biblioteca cifrada, no formato "Cofre Prumo v1" — o mesmo do Prumo para Windows
/// (especificação em docs/cofre-prumo-v1.md no repositório do Windows; implementação de referência em
/// app/vault.py). Um cofre criado num aparelho abre no outro com a mesma senha ou a mesma chave de recuperação.
///
/// - Chave-mestra: 256 bits aleatórios, embrulhados (AES-256-GCM) pela senha (Argon2id, 64 MiB, 3 passadas,
///   1 via) e pela chave de recuperação (160 bits, HKDF-SHA256), no arquivo `.prumo/cofre.prumo`.
/// - Cada PDF vira um `.prumo`: cabeçalho com o id do cofre, o id do arquivo e a chave do arquivo embrulhada;
///   metadados cifrados; conteúdo em blocos de 1 MiB. Toda gravação usa chave de arquivo nova.
/// - Trancar apaga a chave-mestra e as chaves derivadas da memória (o Swift e o CryptoKit podem ter feito
///   cópias internas que não dá para zerar; o desenho reduz, mas não elimina, esse risco).
final class PrumoVault: @unchecked Sendable {
    static let format = "cofre-prumo"
    static let version = 1
    static let keyfileName = "cofre.prumo"
    static let ext = "prumo"
    static let magic: [UInt8] = Array("PRUMOCF".utf8) + [0x01]
    static let chunk = 1_048_576
    static let tagSize = 16
    static let headSize = 120
    static let maxMeta = 1_048_576
    static let defaultMemoryKiB = 65_536
    static let defaultIterations = 3
    static let defaultLanes = 1
    static let recoveryAlphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ234567")

    let keyfile: URL
    let vaultID: String
    private let idBytes: Data
    private var data: [String: Any]
    private var master: SymmetricKey?
    private var subkeys: [String: SymmetricKey] = [:]
    private let lock = NSLock()

    private init(keyfile: URL, data: [String: Any], vaultID: String, idBytes: Data) {
        self.keyfile = keyfile
        self.data = data
        self.vaultID = vaultID
        self.idBytes = idBytes
    }

    // MARK: - Erros

    static var damaged: UserFacingError { UserFacingError(L("O arquivo do cofre está danificado ou foi alterado.")) }
    static var locked: UserFacingError { UserFacingError(L("O cofre está trancado.")) }
    static var wrongVault: UserFacingError { UserFacingError(L("Este arquivo é de outro cofre do Prumo.")) }

    // MARK: - Criar e abrir

    static func keyfileURL(metaDir: URL) -> URL { metaDir.appendingPathComponent(keyfileName) }

    static func exists(metaDir: URL) -> Bool {
        FileManager.default.fileExists(atPath: keyfileURL(metaDir: metaDir).path)
    }

    /// Cria o cofre e grava o arquivo de chaves. Devolve o cofre aberto e a chave de recuperação para mostrar.
    /// Os parâmetros opcionais existem para os testes (vetores fixos).
    static func create(metaDir: URL, password: String, master: Data? = nil, recovery: Data? = nil,
                       salt: Data? = nil, vaultID: String? = nil, memoryKiB: Int = defaultMemoryKiB,
                       iterations: Int = defaultIterations, lanes: Int = defaultLanes) throws -> (PrumoVault, String) {
        let id = vaultID ?? UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        guard let idBytes = hexData(id), idBytes.count == 16 else { throw damaged }
        let created = ISO8601DateFormatter().string(from: Date())
        let v = PrumoVault(keyfile: keyfileURL(metaDir: metaDir),
                           data: ["format": format, "version": version, "vault_id": id, "created": created],
                           vaultID: id, idBytes: idBytes)
        v.master = SymmetricKey(data: master ?? randomBytes(32))
        let raw = recovery ?? randomBytes(20)
        try v.wrapPassword(password, salt: salt, memoryKiB: memoryKiB, iterations: iterations, lanes: lanes)
        try v.wrapRecovery(raw)
        v.data["check"] = try v.derive("controle").withUnsafeBytes { Data($0.prefix(16)) }.base64EncodedString()
        try v.save()
        return (v, recoveryCode(raw))
    }

    static func load(_ keyfile: URL) throws -> PrumoVault {
        let raw: Data
        do { raw = try Data(contentsOf: keyfile) } catch {
            throw UserFacingError(L("Não foi possível ler o arquivo de chaves do cofre."))
        }
        guard raw.count <= maxMeta,
              let obj = try? JSONSerialization.jsonObject(with: raw), let d = obj as? [String: Any],
              d["format"] as? String == format else { throw damaged }
        guard (d["version"] as? NSNumber)?.intValue == version else {
            throw UserFacingError(L("Este cofre foi criado por uma versão mais nova do Prumo. Atualize o Prumo."))
        }
        guard let id = d["vault_id"] as? String, id.count == 32, let idBytes = hexData(id), idBytes.count == 16,
              d["password"] is [String: Any], d["recovery"] is [String: Any] else { throw damaged }
        return PrumoVault(keyfile: keyfile, data: d, vaultID: id.lowercased(), idBytes: idBytes)
    }

    private func save() throws {
        try FileManager.default.createDirectory(at: keyfile.deletingLastPathComponent(), withIntermediateDirectories: true)
        let out = try JSONSerialization.data(withJSONObject: data,
                                             options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        try out.write(to: keyfile, options: .atomic)
    }

    private func wrapPassword(_ password: String, salt: Data?, memoryKiB: Int, iterations: Int, lanes: Int) throws {
        let salt = salt ?? Self.randomBytes(16)
        let kek = try Self.argon2id(password, salt: salt, memoryKiB: memoryKiB, iterations: iterations, lanes: lanes)
        let info: [String: Any] = ["kdf": "argon2id", "memory_kib": memoryKiB, "iterations": iterations,
                                   "lanes": lanes, "salt": salt.base64EncodedString()]
        let nonce = Self.randomBytes(12)
        let ct = try Self.seal(try needMaster().withUnsafeBytes { Data($0) }, key: kek, nonce: nonce,
                               aad: keyfileAAD("password", info))
        var entry = info
        entry["nonce"] = nonce.base64EncodedString()
        entry["wrapped"] = ct.base64EncodedString()
        data["password"] = entry
    }

    private func wrapRecovery(_ raw: Data) throws {
        let salt = Self.randomBytes(16)
        let kek = Self.hkdf(SymmetricKey(data: raw), salt: salt, info: "cofre-prumo v1 recuperacao")
        let info: [String: Any] = ["kdf": "hkdf-sha256", "salt": salt.base64EncodedString()]
        let nonce = Self.randomBytes(12)
        let ct = try Self.seal(try needMaster().withUnsafeBytes { Data($0) }, key: kek, nonce: nonce,
                               aad: keyfileAAD("recovery", info))
        var entry = info
        entry["nonce"] = nonce.base64EncodedString()
        entry["wrapped"] = ct.base64EncodedString()
        data["recovery"] = entry
    }

    /// Dados autenticados do arquivo de chaves: JSON canônico (chaves em ordem, sem espaços), como o
    /// `json.dumps(..., sort_keys=True, separators=(",", ":"))` do Windows. Os valores são números e texto ASCII.
    private func keyfileAAD(_ label: String, _ extra: [String: Any]) -> Data {
        var all: [String: Any] = ["format": Self.format, "version": Self.version, "vault_id": vaultID, "wrap": label]
        for (k, v) in extra { all[k] = v }
        let parts = all.keys.sorted().map { key -> String in
            let value: String
            if let s = all[key] as? String {
                value = "\"" + s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
            } else if let n = all[key] as? Int {
                value = String(n)
            } else {
                value = "null"
            }
            return "\"\(key)\":\(value)"
        }
        return Data(("{" + parts.joined(separator: ",") + "}").utf8)
    }

    // MARK: - Destrancar e trancar

    var isUnlocked: Bool {
        lock.lock(); defer { lock.unlock() }
        return master != nil
    }

    private func unwrap(_ kek: SymmetricKey, label: String, info: [String: Any]) throws -> Bool {
        guard let entry = data[label] as? [String: Any],
              let nonce = Self.b64(entry["nonce"]), let wrapped = Self.b64(entry["wrapped"]) else { throw Self.damaged }
        guard let m = try? Self.open(wrapped, key: kek, nonce: nonce, aad: keyfileAAD(label, info)) else { return false }
        guard m.count == 32 else { throw Self.damaged }
        setMaster(SymmetricKey(data: m))
        return true
    }

    private func setMaster(_ key: SymmetricKey?) {
        lock.lock(); defer { lock.unlock() }
        master = key
        subkeys.removeAll()
    }

    /// Destranca com a senha. Falso se a senha não confere.
    func unlock(password: String) throws -> Bool {
        guard let e = data["password"] as? [String: Any], e["kdf"] as? String == "argon2id",
              let memory = (e["memory_kib"] as? NSNumber)?.intValue,
              let iterations = (e["iterations"] as? NSNumber)?.intValue,
              let lanes = (e["lanes"] as? NSNumber)?.intValue,
              (8 * 1024...4 * 1024 * 1024).contains(memory), (1...64).contains(iterations), (1...64).contains(lanes),
              let salt = Self.b64(e["salt"]) else { throw Self.damaged }
        let kek = try Self.argon2id(password, salt: salt, memoryKiB: memory, iterations: iterations, lanes: lanes)
        return try unwrap(kek, label: "password", info: ["kdf": "argon2id", "memory_kib": memory,
                                                         "iterations": iterations, "lanes": lanes,
                                                         "salt": salt.base64EncodedString()])
    }

    /// Destranca com a chave de recuperação. Falso se a chave não confere.
    func unlock(recovery code: String) throws -> Bool {
        let raw = try Self.parseRecovery(code)
        guard let e = data["recovery"] as? [String: Any], e["kdf"] as? String == "hkdf-sha256",
              let salt = Self.b64(e["salt"]) else { throw Self.damaged }
        let kek = Self.hkdf(SymmetricKey(data: raw), salt: salt, info: "cofre-prumo v1 recuperacao")
        return try unwrap(kek, label: "recovery", info: ["kdf": "hkdf-sha256", "salt": salt.base64EncodedString()])
    }

    /// Destranca com a chave-mestra guardada no aparelho (Face ID). Confere contra o valor de controle.
    func unlock(master m: Data) -> Bool {
        guard m.count == 32, let check = Self.b64(data["check"]) else { return false }
        let key = SymmetricKey(data: m)
        let mine = Self.hkdf(key, salt: idBytes, info: "cofre-prumo v1 controle").withUnsafeBytes { Data($0.prefix(16)) }
        guard Self.constantTimeEqual(mine, check) else { return false }
        setMaster(key)
        return true
    }

    func lockNow() { setMaster(nil) }

    private func needMaster() throws -> SymmetricKey {
        lock.lock(); defer { lock.unlock() }
        guard let m = master else { throw Self.locked }
        return m
    }

    private func derive(_ purpose: String) throws -> SymmetricKey {
        lock.lock()
        if let k = subkeys[purpose] { lock.unlock(); return k }
        guard let m = master else { lock.unlock(); throw Self.locked }
        let k = Self.hkdf(m, salt: idBytes, info: "cofre-prumo v1 \(purpose)")
        subkeys[purpose] = k
        lock.unlock()
        return k
    }

    // MARK: - Senha e recuperação (com o cofre aberto)

    /// Troca a senha: só reembrulha a chave-mestra. Nenhum PDF é reescrito.
    func changePassword(_ newPassword: String) throws {
        _ = try needMaster()
        try wrapPassword(newPassword, salt: nil, memoryKiB: Self.defaultMemoryKiB,
                         iterations: Self.defaultIterations, lanes: Self.defaultLanes)
        try save()
    }

    /// Outra chave de recuperação (a anterior deixa de valer).
    func newRecovery() throws -> String {
        _ = try needMaster()
        let raw = Self.randomBytes(20)
        try wrapRecovery(raw)
        try save()
        return Self.recoveryCode(raw)
    }

    /// Cópia da chave-mestra para guardar no aparelho (Chaves do iPhone com Face ID). Use e descarte.
    func masterCopy() throws -> Data { try needMaster().withUnsafeBytes { Data($0) } }

    // MARK: - Arquivos .prumo

    /// Conteúdo → arquivo .prumo inteiro. Chave de arquivo nova a cada chamada. Sem `kind`, os metadados levam o
    /// SHA-256 do conteúdo (como no Windows).
    func seal(_ content: Data, meta: [String: Any] = [:]) throws -> Data {
        var meta = meta
        if meta["kind"] == nil {
            meta["sha256"] = SHA256.hash(data: content).map { String(format: "%02x", $0) }.joined()
        }
        let fileKey = Self.randomBytes(32)
        let fileID = Self.randomBytes(16)
        var head = Data(Self.magic) + idBytes + fileID + Self.le32(UInt32(Self.chunk))
        let prefix = head
        let wrapNonce = Self.randomBytes(12)
        let wrapped = try Self.seal(fileKey, key: try derive("arquivos"), nonce: wrapNonce, aad: prefix)
        let metaJSON = try JSONSerialization.data(withJSONObject: meta, options: [.sortedKeys, .withoutEscapingSlashes])
        let metaNonce = Self.randomBytes(12)
        head += wrapNonce + wrapped + Self.le32(UInt32(metaJSON.count + Self.tagSize)) + metaNonce
        let key = SymmetricKey(data: fileKey)
        var out = head
        out += try Self.seal(metaJSON, key: key, nonce: metaNonce, aad: head)
        let n = max(1, (content.count + Self.chunk - 1) / Self.chunk)
        for i in 0..<n {
            let start = content.startIndex + i * Self.chunk
            let end = min(start + Self.chunk, content.endIndex)
            out += try Self.seal(content[start..<end], key: key, nonce: Self.chunkNonce(i, last: i == n - 1), aad: fileID)
        }
        return out
    }

    /// Arquivo .prumo → conteúdo e metadados. Recusa qualquer alteração.
    func open(_ blob: Data) throws -> (data: Data, meta: [String: Any]) {
        let b = Data(blob)
        let h = try header(b)
        let fileKey: Data
        let metaRaw: Data
        do {
            fileKey = try Self.open(h.wrapped, key: try derive("arquivos"), nonce: h.wrapNonce, aad: b.prefix(44))
            metaRaw = try Self.open(b.subdata(in: Self.headSize..<(Self.headSize + h.metaLen)), key: SymmetricKey(data: fileKey),
                                    nonce: h.metaNonce, aad: b.prefix(Self.headSize))
        } catch let e as UserFacingError { throw e } catch { throw Self.damaged }
        let key = SymmetricKey(data: fileKey)
        let bodyStart = Self.headSize + h.metaLen
        let bodyLen = b.count - bodyStart
        let piece = Self.chunk + Self.tagSize
        let n = max(1, (bodyLen + piece - 1) / piece)
        var out = Data()
        out.reserveCapacity(max(0, bodyLen - n * Self.tagSize))
        for i in 0..<n {
            let s = bodyStart + i * piece
            let e = min(s + piece, b.count)
            guard e - s >= Self.tagSize else { throw Self.damaged }
            do {
                out += try Self.open(b.subdata(in: s..<e), key: key, nonce: Self.chunkNonce(i, last: i == n - 1), aad: h.fileID)
            } catch { throw Self.damaged }
        }
        let meta = (try? JSONSerialization.jsonObject(with: metaRaw)) as? [String: Any] ?? [:]
        return (out, meta)
    }

    /// Só os metadados (bastam o cabeçalho e o bloco de metadados; o conteúdo não é decifrado).
    func metaOf(_ headAndMeta: Data) throws -> [String: Any] {
        let b = Data(headAndMeta)
        let h = try header(b, needBody: false)
        guard b.count >= Self.headSize + h.metaLen else { throw Self.damaged }
        do {
            let fileKey = try Self.open(h.wrapped, key: try derive("arquivos"), nonce: h.wrapNonce, aad: b.prefix(44))
            let raw = try Self.open(b.subdata(in: Self.headSize..<(Self.headSize + h.metaLen)), key: SymmetricKey(data: fileKey),
                                    nonce: h.metaNonce, aad: b.prefix(Self.headSize))
            return (try? JSONSerialization.jsonObject(with: raw)) as? [String: Any] ?? [:]
        } catch let e as UserFacingError where e.message == Self.locked.message { throw e } catch { throw Self.damaged }
    }

    /// Metadados de um arquivo .prumo no disco (lê só o começo do arquivo).
    func meta(of url: URL) -> [String: Any]? {
        guard let fh = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? fh.close() }
        guard let head = try? fh.read(upToCount: Self.headSize), head.count == Self.headSize,
              Array(head.prefix(8)) == Self.magic else { return nil }
        let metaLen = Int(Self.readLE32(head, at: 104))
        guard (Self.tagSize...Self.maxMeta).contains(metaLen), let rest = try? fh.read(upToCount: metaLen) else { return nil }
        return try? metaOf(head + rest)
    }

    private struct Header {
        let fileID: Data, wrapNonce: Data, wrapped: Data, metaLen: Int, metaNonce: Data
    }

    private func header(_ b: Data, needBody: Bool = true) throws -> Header {
        guard b.count >= Self.headSize, Array(b.prefix(8)) == Self.magic else {
            throw UserFacingError(L("Este arquivo não é do cofre do Prumo."))
        }
        guard b.subdata(in: 8..<24) == idBytes else { throw Self.wrongVault }
        let chunk = Self.readLE32(b, at: 40)
        let metaLen = Int(Self.readLE32(b, at: 104))
        guard Int(chunk) == Self.chunk, (Self.tagSize...Self.maxMeta).contains(metaLen) else { throw Self.damaged }
        if needBody, Self.headSize + metaLen > b.count { throw Self.damaged }
        return Header(fileID: b.subdata(in: 24..<40), wrapNonce: b.subdata(in: 44..<56), wrapped: b.subdata(in: 56..<104),
                      metaLen: metaLen, metaNonce: b.subdata(in: 108..<120))
    }

    // MARK: - Dados locais (texto extraído, versões para desfazer): "PRL1" ‖ nonce ‖ AES-256-GCM

    func sealLocal(_ content: Data, purpose: String) throws -> Data {
        let nonce = Self.randomBytes(12)
        return Data("PRL1".utf8) + nonce + (try Self.seal(content, key: try derive("local " + purpose), nonce: nonce,
                                                            aad: Data(purpose.utf8)))
    }

    func openLocal(_ blob: Data, purpose: String) throws -> Data {
        let b = Data(blob)
        guard b.count >= 4 + 12 + Self.tagSize, b.prefix(4) == Data("PRL1".utf8) else { throw Self.damaged }
        do {
            return try Self.open(b.subdata(in: 16..<b.count), key: try derive("local " + purpose),
                                 nonce: b.subdata(in: 4..<16), aad: Data(purpose.utf8))
        } catch let e as UserFacingError where e.message == Self.locked.message { throw e } catch { throw Self.damaged }
    }

    static func isSealed(_ data: Data) -> Bool { Array(data.prefix(8)) == magic }

    static func isSealed(url: URL) -> Bool {
        guard let fh = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? fh.close() }
        return (try? fh.read(upToCount: 8)).map { Array($0) == magic } ?? false
    }

    // MARK: - Chave de recuperação

    /// 20 bytes → 32 letras e números em 8 grupos de 4, mais um grupo de conferência.
    static func recoveryCode(_ raw: Data) -> String {
        let body = base32(raw)
        let check = String(base32(Data(SHA256.hash(data: Data("cofre-prumo recuperacao".utf8) + raw))).prefix(4))
        let chars = Array(body)
        var groups: [String] = stride(from: 0, to: 32, by: 4).map { String(chars[$0..<$0 + 4]) }
        groups.append(check)
        return groups.joined(separator: "-")
    }

    /// Texto digitado → 20 bytes. Aceita minúsculas, espaços e hífens; 0, 1 e 8 viram O, I e B.
    static func parseRecovery(_ code: String) throws -> Data {
        var s = code.uppercased().filter { !$0.isWhitespace && !"-_.".contains($0) }
        s = String(s.map { $0 == "0" ? "O" : $0 == "1" ? "I" : $0 == "8" ? "B" : $0 })
        guard s.count == 36, s.allSatisfy({ recoveryAlphabet.contains($0) }), let raw = unbase32(String(s.prefix(32))),
              raw.count == 20 else {
            throw UserFacingError(L("A chave de recuperação tem 36 letras e números, em 9 grupos de 4."))
        }
        guard recoveryCode(raw).replacingOccurrences(of: "-", with: "").suffix(4) == s.suffix(4) else {
            throw UserFacingError(L("A chave de recuperação está com algum erro de digitação."))
        }
        return raw
    }

    static func base32(_ data: Data) -> String {
        var out = ""
        var buffer = 0, bits = 0
        for byte in data {
            buffer = (buffer << 8) | Int(byte)
            bits += 8
            while bits >= 5 {
                out.append(recoveryAlphabet[(buffer >> (bits - 5)) & 31])
                bits -= 5
            }
            buffer &= (1 << bits) - 1
        }
        if bits > 0 { out.append(recoveryAlphabet[(buffer << (5 - bits)) & 31]) }
        return out
    }

    static func unbase32(_ s: String) -> Data? {
        var out = Data()
        var buffer = 0, bits = 0
        for ch in s {
            guard let v = recoveryAlphabet.firstIndex(of: ch) else { return nil }
            buffer = (buffer << 5) | v
            bits += 5
            if bits >= 8 {
                out.append(UInt8((buffer >> (bits - 8)) & 0xFF))
                bits -= 8
                buffer &= (1 << bits) - 1
            }
        }
        return out
    }

    // MARK: - Primitivas

    static func argon2id(_ password: String, salt: Data, memoryKiB: Int, iterations: Int, lanes: Int) throws -> SymmetricKey {
        let pwd = Array(password.utf8)
        let s = Array(salt)
        var out = [UInt8](repeating: 0, count: 32)
        let rc = argon2id_hash_raw(UInt32(iterations), UInt32(memoryKiB), UInt32(lanes), pwd, pwd.count, s, s.count,
                                   &out, out.count)
        guard rc == Int32(ARGON2_OK.rawValue) else {
            throw UserFacingError(L("Não foi possível calcular a chave do cofre (memória insuficiente?)."))
        }
        defer { out.withUnsafeMutableBytes { _ = memset($0.baseAddress!, 0, $0.count) } }
        return SymmetricKey(data: out)
    }

    static func hkdf(_ key: SymmetricKey, salt: Data, info: String) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(inputKeyMaterial: key, salt: salt, info: Data(info.utf8), outputByteCount: 32)
    }

    static func seal<D: DataProtocol>(_ plain: D, key: SymmetricKey, nonce: Data, aad: Data) throws -> Data {
        let box = try AES.GCM.seal(plain, using: key, nonce: try AES.GCM.Nonce(data: nonce), authenticating: aad)
        return box.ciphertext + box.tag
    }

    static func open(_ blob: Data, key: SymmetricKey, nonce: Data, aad: Data) throws -> Data {
        guard blob.count >= tagSize else { throw damaged }
        let ct = blob.prefix(blob.count - tagSize)
        let tag = blob.suffix(tagSize)
        let box = try AES.GCM.SealedBox(nonce: try AES.GCM.Nonce(data: nonce), ciphertext: ct, tag: tag)
        return try AES.GCM.open(box, using: key, authenticating: aad)
    }

    static func open(_ blob: Data, key: Data, nonce: Data, aad: Data) throws -> Data {
        try open(blob, key: SymmetricKey(data: key), nonce: nonce, aad: aad)
    }

    static func chunkNonce(_ index: Int, last: Bool) -> Data {
        var n = Data(count: 12)
        var be = UInt64(index).bigEndian
        withUnsafeBytes(of: &be) { n.replaceSubrange(0..<8, with: $0) }
        n[11] = last ? 1 : 0
        return n
    }

    static func le32(_ v: UInt32) -> Data {
        var x = v.littleEndian
        return withUnsafeBytes(of: &x) { Data($0) }
    }

    static func readLE32(_ d: Data, at offset: Int) -> UInt32 {
        let s = d.startIndex + offset
        return UInt32(d[s]) | UInt32(d[s + 1]) << 8 | UInt32(d[s + 2]) << 16 | UInt32(d[s + 3]) << 24
    }

    static func randomBytes(_ n: Int) -> Data {
        var g = SystemRandomNumberGenerator()
        return Data((0..<n).map { _ in UInt8.random(in: 0...255, using: &g) })
    }

    static func b64(_ value: Any?) -> Data? {
        guard let s = value as? String else { return nil }
        return Data(base64Encoded: s)
    }

    static func hexData(_ s: String) -> Data? {
        let chars = Array(s.lowercased())
        guard chars.count % 2 == 0 else { return nil }
        var out = Data()
        var i = 0
        while i < chars.count {
            guard let b = UInt8(String(chars[i...i + 1]), radix: 16) else { return nil }
            out.append(b)
            i += 2
        }
        return out
    }

    static func constantTimeEqual(_ a: Data, _ b: Data) -> Bool {
        guard a.count == b.count else { return false }
        var diff: UInt8 = 0
        for (x, y) in zip(a, b) { diff |= x ^ y }
        return diff == 0
    }
}
