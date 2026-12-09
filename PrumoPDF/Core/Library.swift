import Combine
import CryptoKit
import Foundation
import PDFKit

/// Informações que o app guarda sobre cada PDF (o arquivo em si fica na pasta Documentos).
struct DocMeta: Codable, Hashable {
    var id: String
    var path: String                 // caminho relativo, ex.: "Clientes/Petição.pdf"
    var favorite = false
    var pendingOCR = false           // o usuário escolheu "Mais tarde"
    var isOCRResult = false          // arquivo criado pelo OCR do app
    var ocrCopyID: String?           // cópia com OCR gerada a partir deste arquivo
    var sourceID: String?            // arquivo de origem (para os arquivos com OCR)
    var textStatus: TextStatus?
    var pageCount: Int?
    var ocrPages: [Int]?             // páginas que precisam de OCR
    var signature: String?           // tamanho + data; quando muda, o arquivo é reanalisado
    var reviewPages: [Int]?          // páginas com baixa confiança no OCR
    var ocrConfidence: Double?
    var lastOpened: Date?
    var hasUndo = false
    var added: Date?
    var locked: Bool?                // PDF protegido por senha
    var signed: Int?                 // quantas assinaturas digitais o PDF tem
    var stampSpot: [Double]?         // [página, x, y] do carimbo da assinatura, padrão deste documento

    init(id: String = UUID().uuidString, path: String, added: Date? = Date()) {
        self.id = id
        self.path = path
        self.added = added
    }

    // Decodificação tolerante: campos novos em versões futuras não quebram os dados antigos.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        path = try c.decode(String.self, forKey: .path)
        favorite = try c.decodeIfPresent(Bool.self, forKey: .favorite) ?? false
        pendingOCR = try c.decodeIfPresent(Bool.self, forKey: .pendingOCR) ?? false
        isOCRResult = try c.decodeIfPresent(Bool.self, forKey: .isOCRResult) ?? false
        ocrCopyID = try c.decodeIfPresent(String.self, forKey: .ocrCopyID)
        sourceID = try c.decodeIfPresent(String.self, forKey: .sourceID)
        textStatus = try? c.decodeIfPresent(TextStatus.self, forKey: .textStatus)
        pageCount = try c.decodeIfPresent(Int.self, forKey: .pageCount)
        ocrPages = try c.decodeIfPresent([Int].self, forKey: .ocrPages)
        signature = try c.decodeIfPresent(String.self, forKey: .signature)
        reviewPages = try c.decodeIfPresent([Int].self, forKey: .reviewPages)
        ocrConfidence = try c.decodeIfPresent(Double.self, forKey: .ocrConfidence)
        lastOpened = try c.decodeIfPresent(Date.self, forKey: .lastOpened)
        hasUndo = try c.decodeIfPresent(Bool.self, forKey: .hasUndo) ?? false
        added = try c.decodeIfPresent(Date.self, forKey: .added)
        locked = try c.decodeIfPresent(Bool.self, forKey: .locked)
        signed = try? c.decodeIfPresent(Int.self, forKey: .signed)
        stampSpot = try? c.decodeIfPresent([Double].self, forKey: .stampSpot)
    }

    var isSigned: Bool { (signed ?? 0) > 0 }
}

/// Id de documento: letras, números, hífen e sublinhado, até 64 (o Prumo cria UUIDs). O id vira nome de arquivo;
/// um id vindo de fora (arquivo compartilhado) com barras ou pontos poderia apontar para fora das pastas do Prumo.
enum DocID {
    static func isValid(_ s: String?) -> Bool {
        guard let s, (1...64).contains(s.utf8.count), let first = s.unicodeScalars.first,
              CharacterSet.alphanumerics.contains(first), s.allSatisfy({ $0.isASCII }) else { return false }
        return s.unicodeScalars.allSatisfy { CharacterSet.alphanumerics.contains($0) || $0 == "-" || $0 == "_" }
    }
}

struct PDFItem: Identifiable, Hashable {
    let id: String
    /// O arquivo na biblioteca: o PDF ou, com o cofre, o `.prumo` cifrado.
    let fileURL: URL
    /// Com o cofre: onde fica a cópia decifrada, só dentro do Prumo (ver VaultWorkspace).
    let workURL: URL?
    let relativePath: String
    let size: Int64
    let modified: Date
    var meta: DocMeta

    init(id: String, url: URL, relativePath: String, size: Int64, modified: Date, meta: DocMeta, workURL: URL? = nil) {
        self.id = id
        self.fileURL = url
        self.workURL = workURL
        self.relativePath = relativePath
        self.size = size
        self.modified = modified
        self.meta = meta
    }

    /// O PDF para ler. Com o cofre, a cópia decifrada (feita na hora, se ainda não existir).
    var url: URL {
        guard let w = workURL else { return fileURL }
        return VaultWorkspace.shared.materialize(sealed: fileURL, work: w)
    }

    /// O endereço do PDF sem decifrar nada agora (miniaturas: a cópia é feita em segundo plano).
    var peekURL: URL { workURL ?? fileURL }

    var name: String { ((relativePath as NSString).lastPathComponent as NSString).deletingPathExtension }
    var folder: String { (relativePath as NSString).deletingLastPathComponent }
    var folderName: String { folder.isEmpty ? L("Sem pasta") : (folder as NSString).lastPathComponent }
    /// Muda sempre que o arquivo muda (usado no cache de miniaturas).
    var version: String { "\(size)-\(Int(modified.timeIntervalSince1970 * 1000))" }
    var pageCount: Int? { meta.pageCount }
    var lastActivity: Date { max(meta.lastOpened ?? .distantPast, modified) }
}

struct FolderItem: Identifiable, Hashable {
    var id: String { path }
    let path: String
    var name: String { (path as NSString).lastPathComponent }
    var parent: String { (path as NSString).deletingLastPathComponent }
    var depth: Int { path.split(separator: "/").count - 1 }
    let docCount: Int        // PDFs diretamente nesta pasta
    let totalDocCount: Int   // incluindo subpastas
    let subfolderCount: Int
}

enum DocList: String, Hashable, CaseIterable {
    case all, recent, pendingOCR, ocr, favorites

    var title: String {
        switch self {
        case .all: return L("Todos os PDFs")
        case .recent: return L("Recentes")
        case .pendingOCR: return L("Sem OCR")
        case .ocr: return L("Com OCR")
        case .favorites: return L("Favoritos")
        }
    }
}

/// Biblioteca de PDFs: arquivos e pastas reais dentro de Documentos (visíveis no app Arquivos,
/// em "No meu iPhone") e metadados guardados à parte.
@MainActor
final class Library: ObservableObject {
    static let shared = Library()

    @Published private(set) var items: [PDFItem] = []
    @Published private(set) var folders: [FolderItem] = []
    @Published private(set) var isAnalyzing = false

    /// Pasta da biblioteca: Documentos (No meu iPhone › Prumo PDF) ou uma pasta escolhida na nuvem.
    @Published private(set) var root: URL
    let localRoot: URL
    let supportDir: URL
    let versionsDir: URL
    let textCacheDir: URL
    let tempDir: URL
    private var metaURL: URL
    /// Pasta da nuvem escolhida (com o acesso que o app Arquivos deu) e problemas ao abri-la.
    private var cloudAccessURL: URL?
    @Published private(set) var cloudProblem: String?
    @Published private(set) var downloadingCount = 0
    // Sincronização com outros aparelhos pelo .prumo/library.json (ver LibrarySync.swift).
    var diskStamp: String?
    var diskEntries: [String: [String: Any]] = [:]
    var syncSnap: [String: SharedMeta] = [:]
    var knownPaths = Set<String>()
    private var inFlight = Set<String>()
    private var downloadRetry: Task<Void, Never>?
    private var metas: [String: DocMeta] = [:]
    private var texts: [String: String] = [:]
    private var analysisTask: Task<Void, Never>?
    private let fm = FileManager.default
    /// Cofre da biblioteca (ver Vault.swift): nil sem cofre. Trancado, a biblioteca fica vazia na tela.
    @Published private(set) var vault: PrumoVault?
    /// Mudou o estado do cofre (trancou, destrancou): a tela de destravar observa isto.
    @Published private(set) var vaultLocked = false
    /// Quantos PDFs soltos o cofre cifrou na última leitura (vindos do app Arquivos ou de outro aparelho).
    private(set) var straysSealed = 0
    /// O arquivo de chaves está na pasta mas não pôde ser lido (danificado, versão mais nova): nada é mostrado.
    @Published private(set) var vaultProblem: String?
    /// Desligando o cofre: os PDFs já decifrados não podem ser cifrados de novo pela leitura da pasta.
    private var unsealing = false
    let workspaceDir: URL

    /// `baseDirectory` existe para os testes; no app usa as pastas padrão do sistema.
    init(baseDirectory: URL? = nil, libraryFolder: URL? = nil) {
        let fm = FileManager.default
        if let base = baseDirectory {
            localRoot = base.appendingPathComponent("Documents", isDirectory: true)
            supportDir = base.appendingPathComponent("Support", isDirectory: true)
            textCacheDir = base.appendingPathComponent("Caches/Text", isDirectory: true)
            tempDir = base.appendingPathComponent("tmp", isDirectory: true)
        } else {
            localRoot = fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
            supportDir = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("PrumoPDF", isDirectory: true)
            textCacheDir = fm.urls(for: .cachesDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("PrumoPDF/Text", isDirectory: true)
            tempDir = fm.temporaryDirectory.appendingPathComponent("PrumoPDF", isDirectory: true)
        }
        versionsDir = supportDir.appendingPathComponent("Versions", isDirectory: true)
        workspaceDir = supportDir.appendingPathComponent("Cofre aberto", isDirectory: true)
        VaultWorkspace.shared.configure(dir: workspaceDir)
        root = localRoot
        metaURL = supportDir.appendingPathComponent("library.json")
        // Arquivos temporários (PDF montado antes de entrar na biblioteca, resultado do OCR, cofre sendo criado) são
        // texto claro: o que sobrou de uma execução anterior (app fechado no meio) é apagado ao abrir.
        try? fm.removeItem(at: tempDir)
        if baseDirectory == nil {
            let sysTmp = fm.temporaryDirectory
            for name in (try? fm.contentsOfDirectory(atPath: sysTmp.path)) ?? [] where name.hasPrefix("conv-") {
                try? fm.removeItem(at: sysTmp.appendingPathComponent(name))
            }
        }
        for dir in [localRoot, supportDir, versionsDir, textCacheDir, tempDir] {
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        #if os(iOS)
        // Os arquivos novos herdam a proteção da pasta: ilegíveis com o iPhone bloqueado, salvo os já abertos
        // (um OCR em andamento continua gravando).
        try? fm.setAttributes([.protectionKey: FileProtectionType.completeUnlessOpen], ofItemAtPath: tempDir.path)
        #endif
        if let folder = libraryFolder {
            root = folder
            metaURL = Self.metaURL(for: folder, supportDir: supportDir)
            try? fm.createDirectory(at: folder, withIntermediateDirectories: true)
        } else if baseDirectory == nil {
            openSavedCloudFolder()
        }
        detectVault()
        loadMeta()
        reload()
    }

    var isLocal: Bool { root.standardizedFileURL == localRoot.standardizedFileURL }

    nonisolated static func metaURL(for folder: URL, supportDir: URL) -> URL {
        let hash = SHA256.hash(data: Data(folder.standardizedFileURL.path.utf8))
            .prefix(6).map { String(format: "%02x", $0) }.joined()
        return supportDir.appendingPathComponent("library-\(hash).json")
    }

    // MARK: - Biblioteca numa pasta da nuvem (iCloud Drive ou outra nuvem do app Arquivos)

    static let cloudBookmarkKey = "libraryFolderBookmark"
    static let cloudSubfolderKey = "libraryFolderSubfolder"

    /// Nome da nuvem onde está a biblioteca, pelo caminho da pasta.
    var cloudName: String? {
        guard !isLocal else { return nil }
        let p = root.path.lowercased()
        if p.contains("com~apple~clouddocs") || p.contains("mobile documents") { return "iCloud Drive" }
        if p.contains("dropbox") { return "Dropbox" }
        if p.contains("google") { return "Google Drive" }
        if p.contains("onedrive") || p.contains("skydrive") { return "OneDrive" }
        return "nuvem"
    }

    private func openSavedCloudFolder() {
        guard let data = UserDefaults.standard.data(forKey: Self.cloudBookmarkKey) else { return }
        var stale = false
        guard let url = try? URL(resolvingBookmarkData: data, bookmarkDataIsStale: &stale) else {
            cloudProblem = L("Não foi possível abrir a pasta da nuvem. Escolha a pasta de novo em Ajustes › Escolher nuvem.")
            return
        }
        guard url.startAccessingSecurityScopedResource() else {
            cloudProblem = L("O Prumo perdeu a permissão para a pasta da nuvem (Ajustes do iPhone › Privacidade › Arquivos e Pastas). Escolha a pasta de novo em Ajustes › Escolher nuvem.")
            return
        }
        cloudAccessURL = url
        if stale, let fresh = try? url.bookmarkData(options: .minimalBookmark, includingResourceValuesForKeys: nil, relativeTo: nil) {
            UserDefaults.standard.set(fresh, forKey: Self.cloudBookmarkKey)
        }
        let sub = UserDefaults.standard.string(forKey: Self.cloudSubfolderKey) ?? ""
        let folder = sub.isEmpty ? url : url.appendingPathComponent(sub, isDirectory: true)
        try? fm.createDirectory(at: folder, withIntermediateDirectories: true)
        root = folder
        metaURL = Self.metaURL(for: folder, supportDir: supportDir)
    }

    private func switchRoot(to folder: URL) {
        analysisTask?.cancel()
        isAnalyzing = false
        root = folder
        metaURL = folder.standardizedFileURL == localRoot.standardizedFileURL
            ? supportDir.appendingPathComponent("library.json")
            : Self.metaURL(for: folder, supportDir: supportDir)
        metas = [:]
        texts = [:]
        diskStamp = nil
        diskEntries = [:]
        syncSnap = [:]
        knownPaths = []
        inFlight = []
        detectVault()
        loadMeta()
        reload()
    }

    /// Passa a guardar a biblioteca na pasta escolhida no app Arquivos. Se ela não se chamar
    /// "Prumo PDF", usa (ou cria) uma subpasta "Prumo PDF" dentro dela, igual ao Windows.
    /// Com `bringLocal`, os PDFs deste iPhone vão para lá (sem duplicar) e saem do iPhone.
    @discardableResult
    func useCloudFolder(_ picked: URL, bringLocal: Bool) throws -> RestoreResult {
        if bringLocal, vault != nil { throw Self.vaultMoveBlocked }
        guard picked.startAccessingSecurityScopedResource() || fm.isReadableFile(atPath: picked.path) else {
            throw UserFacingError(L("O app Arquivos não deu acesso a essa pasta. Escolha outra (por exemplo, no iCloud Drive)."))
        }
        let sub = picked.lastPathComponent == "Prumo PDF" ? "" : "Prumo PDF"
        let folder = sub.isEmpty ? picked : picked.appendingPathComponent(sub, isDirectory: true)
        do {
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            let probe = folder.appendingPathComponent(".prumo-teste")
            try Data("ok".utf8).write(to: probe)
            try? fm.removeItem(at: probe)
        } catch {
            picked.stopAccessingSecurityScopedResource()
            throw UserFacingError(L("O Prumo não consegue gravar nessa pasta. Nem todo app de nuvem deixa outros apps usarem pastas dele; o iCloud Drive deixa."))
        }
        let bookmark = try picked.bookmarkData(options: .minimalBookmark, includingResourceValuesForKeys: nil, relativeTo: nil)
        let previous = root
        let wasLocal = isLocal
        if let old = cloudAccessURL, old != picked { old.stopAccessingSecurityScopedResource() }
        cloudAccessURL = picked
        UserDefaults.standard.set(bookmark, forKey: Self.cloudBookmarkKey)
        UserDefaults.standard.set(sub, forKey: Self.cloudSubfolderKey)
        cloudProblem = nil
        saveMeta()                      // grava o .prumo/library.json da pasta antiga (favoritos)
        switchRoot(to: folder)
        var result = RestoreResult()
        if bringLocal, previous.standardizedFileURL != folder.standardizedFileURL {
            if vault?.isUnlocked == false { throw Self.vaultTargetLocked }
            result = try restore(from: previous)
            if wasLocal { try removeCopiedFiles(from: previous) }
        }
        return result
    }

    /// Volta a guardar os PDFs só neste iPhone. Com `bringCloud`, copia para cá os PDFs da nuvem
    /// (os da nuvem continuam lá).
    @discardableResult
    func useLocalStorage(bringCloud: Bool) throws -> RestoreResult {
        if bringCloud, vault != nil { throw Self.vaultMoveBlocked }
        let previous = root
        switchRoot(to: localRoot)
        var result = RestoreResult()
        if bringCloud, previous.standardizedFileURL != localRoot.standardizedFileURL {
            result = try restore(from: previous)
        }
        cloudAccessURL?.stopAccessingSecurityScopedResource()
        cloudAccessURL = nil
        UserDefaults.standard.removeObject(forKey: Self.cloudBookmarkKey)
        UserDefaults.standard.removeObject(forKey: Self.cloudSubfolderKey)
        cloudProblem = nil
        return result
    }

    static var vaultMoveBlocked: UserFacingError {
        UserFacingError(L("Com o cofre ligado, os PDFs não podem ser levados para outra pasta. Desligue o cofre antes (Ajustes › Cofre) ou mude de pasta sem levar os PDFs."))
    }

    static var vaultTargetLocked: UserFacingError {
        UserFacingError(L("A pasta escolhida tem um cofre do Prumo. Os PDFs deste iPhone continuam aqui: destranque o cofre e use Ajustes › Restaurar… para trazê-los."))
    }

    /// Apaga do iPhone os PDFs que já estão na biblioteca nova (conferindo o conteúdo de cada um).
    private func removeCopiedFiles(from oldRoot: URL) throws {
        guard let en = fm.enumerator(at: oldRoot, includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
                                     options: [.skipsHiddenFiles]) else { return }
        var bySize: [Int64: [URL]] = [:]
        for item in items { bySize[item.size, default: []].append(item.url) }
        var toDelete: [URL] = []
        for case let url as URL in en where url.pathExtension.lowercased() == "pdf" {
            let full = url.resolvingSymlinksInPath().standardizedFileURL.path
            let base = oldRoot.resolvingSymlinksInPath().standardizedFileURL.path
            if full.hasPrefix(base + "/Inbox/") { continue }
            let size = Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
            let d = Self.digest(url)
            guard let same = bySize[size], same.contains(where: { Self.digest($0) == d }) else {
                throw UserFacingError(LF("“{}” não chegou à nuvem. Nada foi apagado do iPhone.", url.lastPathComponent))
            }
            toDelete.append(url)
        }
        for url in toDelete { try? fm.removeItem(at: url) }
        // Pastas que ficaram vazias.
        if let dirs = try? fm.subpathsOfDirectory(atPath: oldRoot.path) {
            for rel in dirs.sorted(by: { $0.count > $1.count }) where !rel.hasPrefix("Inbox") && !rel.hasPrefix(".") {
                let u = oldRoot.appendingPathComponent(rel)
                if (try? fm.contentsOfDirectory(atPath: u.path))?.allSatisfy({ $0.hasPrefix(".") }) == true,
                   (try? u.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
                    try? fm.removeItem(at: u)
                }
            }
        }
    }

    // MARK: - Leitura

    func reload() {
        if vaultProblem != nil || vault?.isUnlocked == false {   // cofre trancado: nada é lido nem gravado
            vaultLocked = true
            items = []
            folders = []
            return
        }
        vaultLocked = false
        if vault != nil { sealStrays() }
        syncFromDisk()
        let ext = docExt
        var files: [(url: URL, rel: String, size: Int64, modified: Date)] = []
        var dirs: [String] = []
        var downloading = Set<String>()
        let keys: [URLResourceKey] = [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey,
                                      .ubiquitousItemDownloadingStatusKey]
        if let en = fm.enumerator(at: root, includingPropertiesForKeys: keys,
                                  options: [.skipsPackageDescendants]) {
            for case let url as URL in en {
                let rel = relativePath(of: url)
                guard !rel.isEmpty else { continue }
                let name = url.lastPathComponent
                if name.hasPrefix(".") {
                    // PDF do iCloud que ainda não veio para o aparelho: ".Nome.pdf.icloud".
                    if name.hasSuffix(".\(ext).icloud") {
                        let real = url.deletingLastPathComponent()
                            .appendingPathComponent(String(name.dropFirst().dropLast(".icloud".count)))
                        try? fm.startDownloadingUbiquitousItem(at: real)
                        downloading.insert(relativePath(of: real))
                    }
                    if (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true { en.skipDescendants() }
                    continue
                }
                let values = try? url.resourceValues(forKeys: Set(keys))
                let isDir = values?.isDirectory ?? false
                if !isDir, url.pathExtension.lowercased() == ext,
                   let status = values?.ubiquitousItemDownloadingStatus, status != .current {
                    try? fm.startDownloadingUbiquitousItem(at: url)
                    downloading.insert(rel)
                    continue
                }
                if rel == "Inbox" || rel.hasPrefix("Inbox/") {
                    if isDir { en.skipDescendants() }
                    continue
                }
                if isDir {
                    if rel == Self.sharedFolder || rel.hasPrefix(Self.sharedFolder + "/") { en.skipDescendants(); continue }
                    dirs.append(rel)
                } else if url.pathExtension.lowercased() == ext {
                    files.append((url, rel, Int64(values?.fileSize ?? 0), values?.contentModificationDate ?? Date()))
                }
            }
        }

        // Associa cada arquivo aos metadados pelo caminho.
        var byPath: [String: DocMeta] = [:]
        for m in metas.values { byPath[m.path] = m }
        var newMetas: [String: DocMeta] = [:]
        var newItems: [PDFItem] = []
        var usedIDs = Set(metas.keys)
        // PDFs que ainda estão vindo da nuvem: guardam os dados (favorito etc.) até chegarem.
        for rel in downloading { if let m = byPath[rel] { newMetas[m.id] = m } }
        for f in files {
            let meta = byPath[f.rel] ?? newSharedMeta(path: f.rel, usedIDs: &usedIDs)
            newMetas[meta.id] = meta
            var work: URL?
            if vault != nil {
                let w = VaultWorkspace.shared.workURL(id: meta.id, name: (f.url.lastPathComponent as NSString).deletingPathExtension)
                VaultWorkspace.shared.register(work: w, sealed: f.url)
                work = w
            }
            newItems.append(PDFItem(id: meta.id, url: f.url, relativePath: f.rel, size: f.size,
                                    modified: f.modified, meta: meta, workURL: work))
        }
        // Metadados de arquivos que não existem mais: apaga versões, cache de texto e a cópia de trabalho.
        for (id, _) in metas where newMetas[id] == nil {
            try? fm.removeItem(at: versionsDir.appendingPathComponent("\(id).pdf"))
            try? fm.removeItem(at: versionsDir.appendingPathComponent("\(id).\(PrumoVault.ext)"))
            try? fm.removeItem(at: textCacheDir.appendingPathComponent("\(id).txt"))
            VaultWorkspace.shared.forget(id: id)
            texts[id] = nil
        }
        let changed = newMetas != metas
        metas = newMetas
        items = newItems.sorted { $0.modified > $1.modified }
        knownPaths.formUnion(newMetas.values.map { $0.path.lowercased() })
        inFlight = downloading
        downloadingCount = downloading.count
        if !downloading.isEmpty, downloadRetry == nil {
            downloadRetry = Task { [weak self] in
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                self?.downloadRetry = nil
                self?.reload()
            }
        }

        folders = dirs.sorted { $0.localizedStandardCompare($1) == .orderedAscending }.map { path in
            let prefix = path + "/"
            return FolderItem(path: path,
                              docCount: newItems.filter { $0.folder == path }.count,
                              totalDocCount: newItems.filter { $0.relativePath.hasPrefix(prefix) }.count,
                              subfolderCount: dirs.filter { ($0 as NSString).deletingLastPathComponent == path }.count)
        }
        if changed { saveMeta() }
        scheduleAnalysis()
    }

    func item(id: String) -> PDFItem? { items.first { $0.id == id } }
    func item(path: String) -> PDFItem? { items.first { $0.relativePath == path } }
    func folder(path: String) -> FolderItem? { folders.first { $0.path == path } }

    func items(inFolder path: String) -> [PDFItem] {
        items.filter { $0.folder == path }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    func subfolders(of path: String) -> [FolderItem] {
        folders.filter { $0.parent == path }
    }

    var topLevelFolders: [FolderItem] { subfolders(of: "") }

    func needsOCRAttention(_ item: PDFItem) -> Bool {
        if item.meta.locked == true { return false }
        let m = item.meta
        if m.isOCRResult { return false }
        if let copy = m.ocrCopyID, metas[copy] != nil { return false }
        return m.pendingOCR || (m.textStatus?.needsOCR ?? false)
    }

    func items(for list: DocList) -> [PDFItem] {
        switch list {
        case .all:
            return items
        case .recent:
            let limit = Date().addingTimeInterval(-7 * 24 * 3600)
            return items.filter { $0.lastActivity >= limit }.sorted { $0.lastActivity > $1.lastActivity }
        case .pendingOCR:
            return items.filter { needsOCRAttention($0) }
        case .ocr:
            return items.filter { $0.meta.isOCRResult }
        case .favorites:
            return items.filter { $0.meta.favorite }
        }
    }

    func count(for list: DocList) -> Int { items(for: list).count }

    // MARK: - Busca (nome e texto dos PDFs)

    nonisolated static func fold(_ s: String) -> String {
        s.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "pt_BR"))
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    func search(_ query: String, in pool: [PDFItem]? = nil) -> [PDFItem] {
        let q = Self.fold(query)
        guard !q.isEmpty else { return [] }
        let source = pool ?? items
        let byName = source.filter { Self.fold($0.name).contains(q) }
        let nameIDs = Set(byName.map(\.id))
        let byText = source.filter { !nameIDs.contains($0.id) && text(for: $0.id).contains(q) }
        return byName + byText
    }

    private func text(for id: String) -> String {
        if let t = texts[id] { return t }
        var raw = (try? Data(contentsOf: textCacheDir.appendingPathComponent("\(id).txt"))) ?? Data()
        if raw.starts(with: Data("PRL1".utf8)) {           // texto extraído de PDF do cofre: cifrado
            raw = (try? vault?.openLocal(raw, purpose: "texto")) ?? Data()
        }
        let t = String(decoding: raw, as: UTF8.self)
        texts[id] = t
        return t
    }

    // MARK: - Análise em segundo plano

    nonisolated static func signature(size: Int64, modified: Date) -> String {
        "\(size)-\(Int(modified.timeIntervalSince1970))"
    }

    private func scheduleAnalysis() {
        let pending = items
            .filter { $0.meta.signature != Self.signature(size: $0.size, modified: $0.modified) }
            .map { (id: $0.id, url: $0.peekURL, sig: Self.signature(size: $0.size, modified: $0.modified)) }
        guard !pending.isEmpty else { return }
        analysisTask?.cancel()
        isAnalyzing = true
        let cacheDir = textCacheDir
        let v = vault
        analysisTask = Task.detached(priority: .utility) { [weak self] in
            for job in pending {
                if Task.isCancelled { return }
                let analysis = autoreleasepool { Analyzer.analyze(url: VaultWorkspace.shared.ensure(work: job.url)) }
                let folded = Library.fold(analysis?.text ?? "")
                var raw = Data(folded.utf8)
                if let v {                                   // o texto extraído também fica cifrado
                    guard let sealed = try? v.sealLocal(raw, purpose: "texto") else { continue }
                    raw = sealed
                }
                try? raw.write(to: cacheDir.appendingPathComponent("\(job.id).txt"), options: .atomic)
                await self?.applyAnalysis(id: job.id, signature: job.sig, analysis: analysis, folded: folded)
            }
            await self?.finishAnalysis()
        }
    }

    private func applyAnalysis(id: String, signature: String, analysis: DocumentAnalysis?, folded: String) {
        guard var meta = metas[id] else { return }
        meta.signature = signature
        meta.pageCount = analysis?.pageCount
        meta.textStatus = analysis?.status
        meta.ocrPages = analysis?.ocrPages
        meta.locked = analysis?.locked == true ? true : nil
        meta.signed = (analysis?.signed ?? 0) > 0 ? analysis?.signed : nil
        metas[id] = meta
        texts[id] = folded
        if let i = items.firstIndex(where: { $0.id == id }) {
            items[i].meta = meta
        }
    }

    private func finishAnalysis() {
        isAnalyzing = false
        saveMeta()
    }

    // MARK: - Metadados

    private func loadMeta() {
        guard var data = try? Data(contentsOf: metaURL) else { return }
        if data.starts(with: Data("PRL1".utf8)) {          // com o cofre, os metadados deste aparelho também são cifrados
            guard let plain = try? vault?.openLocal(data, purpose: "biblioteca") else { return }
            data = plain
        }
        guard let list = try? JSONDecoder().decode([DocMeta].self, from: data).filter({ DocID.isValid($0.id) }) else { return }
        metas = Dictionary(list.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
    }

    func saveMeta() {
        if vaultProblem != nil || vault?.isUnlocked == false { return }     // trancado: não grava nada
        if syncFromDisk() {
            for i in items.indices { if let m = metas[items[i].id] { items[i].meta = m } }
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard var data = try? encoder.encode(Array(metas.values)) else { return }
        if let v = vault {
            guard let sealed = try? v.sealLocal(data, purpose: "biblioteca") else { return }
            data = sealed
        }
        try? data.write(to: metaURL, options: .atomic)
        BackupPolicy.apply(to: metaURL)
        writeShared()
    }

    /// Para LibrarySync.swift (as metas são privadas).
    var allMetas: [String: DocMeta] {
        get { metas }
        set { metas = newValue }
    }

    private func updateMeta(_ id: String, _ change: (inout DocMeta) -> Void) {
        guard var m = metas[id] else { return }
        change(&m)
        metas[id] = m
        if let i = items.firstIndex(where: { $0.id == id }) { items[i].meta = m }
        saveMeta()
    }

    func setFavorite(_ item: PDFItem, _ value: Bool) { updateMeta(item.id) { $0.favorite = value } }
    func setPendingOCR(_ item: PDFItem, _ value: Bool) { updateMeta(item.id) { $0.pendingOCR = value } }
    func markOpened(_ item: PDFItem) { updateMeta(item.id) { $0.lastOpened = Date() } }

    // MARK: - Caminhos

    func folderURL(_ path: String) -> URL {
        path.isEmpty ? root : root.appendingPathComponent(path, isDirectory: true)
    }

    func relativePath(of url: URL) -> String {
        let base = root.resolvingSymlinksInPath().standardizedFileURL.path
        let full = url.resolvingSymlinksInPath().standardizedFileURL.path
        if full == base { return "" }
        if full.hasPrefix(base + "/") { return String(full.dropFirst(base.count + 1)) }
        // Último recurso: compara sem resolver links simbólicos.
        let base2 = root.standardizedFileURL.path
        let full2 = url.standardizedFileURL.path
        if full2.hasPrefix(base2 + "/") { return String(full2.dropFirst(base2.count + 1)) }
        return url.lastPathComponent
    }

    static func sanitize(_ name: String) -> String {
        var s = name.replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        while s.hasPrefix(".") { s.removeFirst() }
        if s.lowercased().hasSuffix(".pdf") { s = String(s.dropLast(4)) }
        if s.isEmpty { s = L("Documento") }
        return String(s.prefix(150))
    }

    func uniqueURL(folder: String, baseName: String, ext explicitExt: String? = nil) -> URL {
        let dir = folderURL(folder)
        let clean = Self.sanitize(baseName)
        let ext = explicitExt ?? docExt
        var candidate = dir.appendingPathComponent("\(clean).\(ext)")
        var n = 2
        while fm.fileExists(atPath: candidate.path) {
            candidate = dir.appendingPathComponent("\(clean) (\(n)).\(ext)")
            n += 1
        }
        return candidate
    }

    // MARK: - Pastas

    @discardableResult
    func createFolder(named name: String, in parent: String = "") throws -> String {
        let clean = Self.sanitize(name).replacingOccurrences(of: ".pdf", with: "")
        let path = parent.isEmpty ? clean : parent + "/" + clean
        let url = folderURL(path)
        guard !fm.fileExists(atPath: url.path) else { throw UserFacingError(LF("Já existe uma pasta chamada “{}”.", clean)) }
        try fm.createDirectory(at: url, withIntermediateDirectories: true)
        BackupPolicy.apply(to: url)
        reload()
        return path
    }

    func renameFolder(_ path: String, to newName: String) throws {
        let clean = Self.sanitize(newName)
        let parent = (path as NSString).deletingLastPathComponent
        let newPath = parent.isEmpty ? clean : parent + "/" + clean
        guard newPath != path else { return }
        guard !fm.fileExists(atPath: folderURL(newPath).path) else {
            throw UserFacingError(LF("Já existe uma pasta chamada “{}”.", clean))
        }
        try fm.moveItem(at: folderURL(path), to: folderURL(newPath))
        let prefix = path + "/"
        for (id, meta) in metas where meta.path.hasPrefix(prefix) {
            var m = meta
            m.path = newPath + "/" + String(meta.path.dropFirst(prefix.count))
            metas[id] = m
        }
        saveMeta()
        reload()
    }

    func deleteFolder(_ path: String) throws {
        guard !path.isEmpty else { return }
        try fm.removeItem(at: folderURL(path))
        reload()
    }

    // MARK: - Arquivos

    func rename(_ item: PDFItem, to newName: String) throws {
        let clean = Self.sanitize(newName)
        let dest = folderURL(item.folder).appendingPathComponent("\(clean).\(docExt)")
        guard dest.path != item.fileURL.path else { return }
        if fm.fileExists(atPath: dest.path),
           dest.path.lowercased() != item.fileURL.path.lowercased() {
            throw UserFacingError(LF("Já existe um PDF chamado “{}” nesta pasta.", clean))
        }
        try fm.moveItem(at: item.fileURL, to: dest)
        VaultWorkspace.shared.forget(id: item.id)
        updateMeta(item.id) { $0.path = self.relativePath(of: dest) }
        reload()
    }

    func move(_ items: [PDFItem], toFolder folder: String) throws {
        for item in items where item.folder != folder {
            let dest = uniqueURL(folder: folder, baseName: item.name)
            try fm.moveItem(at: item.fileURL, to: dest)
            BackupPolicy.apply(to: dest)
            metas[item.id]?.path = relativePath(of: dest)
        }
        saveMeta()
        reload()
    }

    func delete(_ items: [PDFItem]) throws {
        for item in items {
            try fm.removeItem(at: item.fileURL)
            VaultWorkspace.shared.forget(id: item.id)
        }
        reload()
    }

    @discardableResult
    func duplicate(_ item: PDFItem) throws -> PDFItem? {
        let dest = uniqueURL(folder: item.folder, baseName: LF("{} (cópia)", item.name))
        try copyDocument(item, to: dest)
        return register(dest) { _ in }
    }

    /// Copia PDFs da biblioteca para outra pasta (o original continua onde estava).
    @discardableResult
    func copy(_ items: [PDFItem], toFolder folder: String) throws -> [PDFItem] {
        var out: [PDFItem] = []
        for item in items {
            let dest = uniqueURL(folder: folder, baseName: item.name)
            try copyDocument(item, to: dest)
            let isOCR = item.meta.isOCRResult
            if let copy = register(dest, configure: { $0.isOCRResult = isOCR }) { out.append(copy) }
        }
        return out
    }

    /// Originais que deviam ser apagados (importar movendo) e continuam onde estavam: a cópia não bateu ou o app
    /// da nuvem não deixou apagar.
    private(set) var importKept: [String] = []

    /// O arquivo está dentro da pasta da biblioteca?
    func contains(_ url: URL) -> Bool {
        let base = root.resolvingSymlinksInPath().standardizedFileURL.path + "/"
        return url.resolvingSymlinksInPath().standardizedFileURL.path.hasPrefix(base)
    }

    /// Traz PDFs de fora do app (app Arquivos, "Abrir em…", outros apps) para a biblioteca. Com `move`, o original é
    /// apagado depois de o conteúdo da cópia na biblioteca ser conferido (SHA-256, decifrado se for do cofre), como
    /// no Windows. Arquivos entregues por outros apps na pasta Inbox são sempre apagados (são cópias do próprio app).
    @discardableResult
    func importFiles(_ urls: [URL], into folder: String = "", move: Bool = false) -> [PDFItem] {
        var paths: [String] = []
        importKept = []
        for url in urls {
            let access = url.startAccessingSecurityScopedResource()
            defer { if access { url.stopAccessingSecurityScopedResource() } }
            guard url.pathExtension.lowercased() == "pdf" || PDFDocument(url: url) != nil else { continue }
            let inbox = relativePath(of: url).hasPrefix("Inbox/")
            if move, !inbox, contains(url) { continue }          // já está na biblioteca
            let dest = uniqueURL(folder: folder, baseName: url.deletingPathExtension().lastPathComponent)
            let data: Data
            do {
                data = try Data(contentsOf: url)
                try writeDocument(data, to: dest, name: url.lastPathComponent)
                BackupPolicy.apply(to: dest)
                paths.append(relativePath(of: dest))
            } catch {
                continue
            }
            if inbox {
                try? fm.removeItem(at: url)
            } else if move {
                if Self.plainDigest(dest, vault: vault) == SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined(),
                   Self.deleteOriginal(url) {
                    continue
                }
                importKept.append(url.lastPathComponent)
            }
        }
        reload()
        return paths.compactMap { item(path: $0) }
    }

    /// Apaga um arquivo de fora do app (no app Arquivos ou numa nuvem) pelo coordenador de arquivos do iOS.
    nonisolated static func deleteOriginal(_ url: URL) -> Bool {
        var coordError: NSError?
        var ok = false
        NSFileCoordinator().coordinate(writingItemAt: url, options: .forDeleting, error: &coordError) { u in
            ok = (try? FileManager.default.removeItem(at: u)) != nil
        }
        return ok && coordError == nil
    }

    /// Registra um arquivo recém-gravado na biblioteca.
    @discardableResult
    private func register(_ url: URL, configure: (inout DocMeta) -> Void) -> PDFItem? {
        // No cofre: quem gravou direto na pasta (com o nome .prumo de uniqueURL) deixou o PDF sem cifra.
        if vault != nil, !PrumoVault.isSealed(url: url) {
            guard let data = try? Data(contentsOf: url), (try? writeDocument(data, to: url)) != nil else {
                try? fm.removeItem(at: url)
                return nil
            }
        }
        BackupPolicy.apply(to: url)
        var meta = DocMeta(path: relativePath(of: url))
        configure(&meta)
        metas[meta.id] = meta
        saveMeta()
        reload()
        return item(id: meta.id)
    }

    /// Grava um documento novo (o trabalho pesado roda fora da tela principal).
    func save(newDocument doc: PDFDocument, name: String, folder: String,
              configure: @escaping (inout DocMeta) -> Void = { _ in }) async throws -> PDFItem {
        let dest = uniqueURL(folder: folder, baseName: name)
        if vault != nil {
            // o PDF é montado num arquivo temporário do Prumo e só entra na biblioteca cifrado
            let tmp = newTempURL()
            try await Task.detached(priority: .userInitiated) {
                try PDFOps.write(doc, to: tmp)
            }.value
            defer { try? fm.removeItem(at: tmp) }
            try writeDocument(try Data(contentsOf: tmp), to: dest, name: name + ".pdf")
        } else {
            try await Task.detached(priority: .userInitiated) {
                try PDFOps.write(doc, to: dest)
            }.value
        }
        guard let item = register(dest, configure: configure) else {
            throw UserFacingError(L("O arquivo foi salvo, mas não apareceu na biblioteca."))
        }
        return item
    }

    func save(newData data: Data, name: String, folder: String,
              configure: @escaping (inout DocMeta) -> Void = { _ in }) throws -> PDFItem {
        let dest = uniqueURL(folder: folder, baseName: name)
        try writeDocument(data, to: dest, name: name + ".pdf")
        guard let item = register(dest, configure: configure) else {
            throw UserFacingError(L("O arquivo foi salvo, mas não apareceu na biblioteca."))
        }
        return item
    }

    /// Move um arquivo pronto (ex.: resultado do OCR) para a biblioteca.
    func adopt(fileAt tmp: URL, name: String, folder: String,
               configure: (inout DocMeta) -> Void = { _ in }) throws -> PDFItem {
        let dest = uniqueURL(folder: folder, baseName: name)
        if vault != nil {
            try writeDocument(try Data(contentsOf: tmp), to: dest, name: name + ".pdf")
            try? fm.removeItem(at: tmp)
        } else {
            try fm.moveItem(at: tmp, to: dest)
        }
        guard let item = register(dest, configure: configure) else {
            throw UserFacingError(L("O arquivo foi salvo, mas não apareceu na biblioteca."))
        }
        return item
    }

    func updateAfterOCR(original: PDFItem, result: PDFItem, report: OCRReport) {
        updateMeta(original.id) {
            $0.pendingOCR = false
            $0.ocrCopyID = result.id
        }
        updateMeta(result.id) {
            $0.isOCRResult = true
            $0.sourceID = original.id
            $0.reviewPages = report.reviewPages
            $0.ocrConfidence = report.averageConfidence
        }
    }

    /// Altera o próprio arquivo (incluir, remover, reorganizar páginas).
    /// Antes, guarda a versão atual para o "Desfazer". `keepReview`: a mudança não mexe no texto
    /// (destaques, corte, numeração), então o aviso de revisão do OCR continua valendo.
    func modify(_ item: PDFItem, keepReview: Bool = false, change: @escaping (PDFDocument) throws -> Void) async throws {
        let url = item.url
        let file = item.fileURL
        let backup = versionURL(item)
        let sealedVault = vault
        let tmp = newTempURL()
        let data: Data? = try await Task.detached(priority: .userInitiated) { () throws -> Data? in
            let doc = try PDFOps.open(url)
            try change(doc)
            let fm = FileManager.default
            try? fm.removeItem(at: backup)
            try fm.copyItem(at: file, to: backup)
            if sealedVault == nil {
                try PDFOps.write(doc, to: url)
                return nil
            }
            try PDFOps.write(doc, to: tmp)
            defer { try? fm.removeItem(at: tmp) }
            return try Data(contentsOf: tmp)
        }.value
        if let data { try writeDocument(data, to: file, item: item) }
        finishModify(item, backup: backup, keepReview: keepReview)
    }

    /// Troca o conteúdo do arquivo por dados prontos (numerar páginas, resumo), com "Desfazer".
    func replaceContents(_ item: PDFItem, with data: Data, keepReview: Bool = true) async throws {
        let url = item.fileURL
        let backup = versionURL(item)
        let plain = vault == nil
        try await Task.detached(priority: .userInitiated) {
            guard let check = PDFDocument(data: data), check.pageCount > 0 else {
                throw UserFacingError(L("O PDF gerado não pôde ser conferido; nada foi alterado."))
            }
            let fm = FileManager.default
            try? fm.removeItem(at: backup)
            try fm.copyItem(at: url, to: backup)
            guard plain else { return }
            let tmp = url.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString).tmp.pdf")
            try data.write(to: tmp)
            _ = try fm.replaceItemAt(url, withItemAt: tmp)
        }.value
        if !plain { try writeDocument(data, to: url, item: item) }
        finishModify(item, backup: backup, keepReview: keepReview)
    }

    /// Grava o documento aberto no leitor (com destaques novos), guardando a versão anterior.
    func saveEdited(_ item: PDFItem, document: PDFDocument) async throws {
        guard let data = document.dataRepresentation() else {
            throw UserFacingError(L("Não foi possível salvar os destaques."))
        }
        try await replaceContents(item, with: data, keepReview: true)
    }

    private func finishModify(_ item: PDFItem, backup: URL, keepReview: Bool) {
        BackupPolicy.apply(to: item.fileURL)
        BackupPolicy.apply(to: backup)
        ThumbnailCache.shared.invalidate(url: item.peekURL)
        updateMeta(item.id) {
            $0.hasUndo = true
            $0.signature = nil
            // Depois de mudar as páginas, o relatório de revisão do OCR deixa de valer.
            if !keepReview { $0.reviewPages = nil }
        }
        reload()
    }

    /// Depois de assinar: o PDF passa a ter `count` assinaturas (sem esperar a próxima análise).
    func setStampSpot(_ id: String, _ value: [Double]?) {
        updateMeta(id) { $0.stampSpot = value }
    }

    func markSigned(_ id: String, count: Int) {
        updateMeta(id) { $0.signed = count > 0 ? count : nil }
        if let i = items.firstIndex(where: { $0.id == id }), let m = metas[id] { items[i].meta = m }
    }

    /// Versão anterior (para o Desfazer): uma cópia do arquivo da biblioteca. No cofre, a cópia do `.prumo`
    /// (continua cifrada, como no Windows).
    func versionURL(_ item: PDFItem) -> URL {
        versionsDir.appendingPathComponent("\(item.id).\(item.fileURL.pathExtension.lowercased())")
    }

    func canUndo(_ item: PDFItem) -> Bool {
        item.meta.hasUndo && fm.fileExists(atPath: versionURL(item).path)
    }

    func undo(_ item: PDFItem) throws {
        let backup = versionURL(item)
        guard fm.fileExists(atPath: backup.path) else {
            throw UserFacingError(L("Não há alteração para desfazer."))
        }
        _ = try fm.replaceItemAt(item.fileURL, withItemAt: backup)
        BackupPolicy.apply(to: item.fileURL)
        ThumbnailCache.shared.invalidate(url: item.peekURL)
        updateMeta(item.id) {
            $0.hasUndo = false
            $0.signature = nil
        }
        reload()
    }

    /// Reaplica a escolha de backup a todos os arquivos.
    func applyBackupPreference() {
        let roots = isLocal ? [root, supportDir] : [supportDir]
        let include = AppSettings.includeInBackup
        Task.detached(priority: .utility) {
            BackupPolicy.applyAll(roots: roots, include: include)
        }
    }

    func newTempURL(_ name: String = UUID().uuidString) -> URL {
        tempDir.appendingPathComponent("\(name).pdf")
    }

    // MARK: - Cofre (ver Vault.swift e VaultSession.swift)

    /// Extensão dos documentos da biblioteca: "pdf" ou, com o cofre, "prumo".
    var docExt: String { vault == nil ? "pdf" : PrumoVault.ext }

    var vaultMetaDir: URL { root.appendingPathComponent(Self.sharedFolder, isDirectory: true) }

    /// Lê o arquivo de chaves da pasta da biblioteca (se houver). O cofre começa trancado.
    func detectVault() {
        vaultProblem = nil
        let metaDir = vaultMetaDir
        guard PrumoVault.exists(metaDir: metaDir) else {
            vault = nil
            vaultLocked = false
            VaultWorkspace.shared.set(nil)
            return
        }
        do {
            let v = try PrumoVault.load(PrumoVault.keyfileURL(metaDir: metaDir))
            if let old = vault, old.vaultID == v.vaultID { return }        // o mesmo cofre: continua como está
            vault = v
            vaultLocked = true
            VaultWorkspace.shared.set(v)
        } catch {
            vault = nil
            vaultLocked = true
            vaultProblem = (error as? UserFacingError)?.message ?? L("Não foi possível ler o arquivo de chaves do cofre.")
            VaultWorkspace.shared.set(nil)
        }
    }

    /// O cofre foi destrancado (senha, chave de recuperação ou Face ID): lê os metadados e a pasta.
    func vaultUnlocked() {
        guard let v = vault, v.isUnlocked else { return }
        VaultWorkspace.shared.set(v)
        texts = [:]
        loadMeta()
        reload()
    }

    /// Tranca o cofre: apaga as cópias decifradas, o texto lido e a lista da tela.
    func lockVault() {
        guard let v = vault else { return }
        analysisTask?.cancel()
        isAnalyzing = false
        v.lockNow()
        VaultWorkspace.shared.wipe()
        ThumbnailCache.shared.clear()
        texts = [:]
        metas = [:]
        reload()
    }

    /// Grava um documento na biblioteca. Com o cofre, cifrado e conferido (o arquivo cifrado é aberto de novo e
    /// comparado) antes de gravar; os metadados cifrados levam o nome original, como no Windows. Com `item`, o
    /// nome e a data de entrada continuam os do arquivo anterior e a cópia de trabalho é atualizada.
    func writeDocument(_ data: Data, to dest: URL, name: String? = nil, item: PDFItem? = nil,
                       modified: Date? = nil) throws {
        guard let v = vault else {
            try data.write(to: dest, options: .atomic)
            return
        }
        var meta: [String: Any] = [:]
        if let item, let old = v.meta(of: item.fileURL) {
            for k in ["name", "added", "zone"] { meta[k] = old[k] }
        }
        if meta["name"] == nil {
            meta["name"] = name ?? ((dest.lastPathComponent as NSString).deletingPathExtension + ".pdf")
        }
        meta["modified"] = Int((modified ?? Date()).timeIntervalSince1970)
        if meta["added"] == nil { meta["added"] = Int(Date().timeIntervalSince1970) }
        let sealed = try v.seal(data, meta: meta)
        guard (try? v.open(sealed).data) == data else {
            throw UserFacingError(L("Não foi possível conferir a cópia cifrada. Nada foi alterado."))
        }
        try sealed.write(to: dest, options: .atomic)
        if let w = item?.workURL { VaultWorkspace.shared.refresh(work: w, data: data, sealed: dest) }
    }

    /// Cópia de um documento dentro da biblioteca (no cofre, a cópia do `.prumo`: continua cifrada).
    func copyDocument(_ item: PDFItem, to dest: URL) throws {
        try fm.copyItem(at: item.fileURL, to: dest)
    }

    /// PDF solto na pasta do cofre (copiado pelo app Arquivos ou vindo de outro aparelho): é cifrado e o original
    /// some. Os dados dele (favorito etc.) passam para o arquivo cifrado.
    private func sealStrays() {
        guard let v = vault, v.isUnlocked, !unsealing else { return }
        guard let en = fm.enumerator(at: root, includingPropertiesForKeys: [.isDirectoryKey, .contentModificationDateKey],
                                     options: [.skipsPackageDescendants]) else { return }
        var strays: [URL] = []
        for case let url as URL in en {
            let rel = relativePath(of: url)
            let name = url.lastPathComponent
            let isDir = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
            if name.hasPrefix(".") || rel == "Inbox" || rel.hasPrefix("Inbox/") {
                if isDir { en.skipDescendants() }
                continue
            }
            if !isDir, url.pathExtension.lowercased() == "pdf", !PrumoVault.isSealed(url: url) { strays.append(url) }
        }
        for src in strays {
            let oldRel = relativePath(of: src)
            let folder = (oldRel as NSString).deletingLastPathComponent
            let dest = uniqueURL(folder: folder, baseName: src.deletingPathExtension().lastPathComponent)
            let modified = (try? src.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? Date()
            do {
                try writeDocument(try Data(contentsOf: src), to: dest, name: src.lastPathComponent, modified: modified)
                try fm.removeItem(at: src)
            } catch {
                try? fm.removeItem(at: dest)
                continue
            }
            if let m = metas.values.first(where: { $0.path.lowercased() == oldRel.lowercased() }) {
                metas[m.id]?.path = relativePath(of: dest)
            }
            straysSealed += 1
        }
    }

    /// Cria um cofre novo numa pasta temporária do Prumo, sem mexer na biblioteca. A biblioteca só passa para o
    /// cofre em `migrateToVault`, depois de a pessoa guardar a chave de recuperação.
    func prepareVault(password: String) async throws -> (vault: PrumoVault, recovery: String) {
        let dir = tempDir.appendingPathComponent("cofre-novo-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let created = try await Task.detached(priority: .userInitiated) { () throws -> (PrumoVault, String) in
            try PrumoVault.create(metaDir: dir, password: password)
        }.value
        return (vault: created.0, recovery: created.1)
    }

    /// Liga o cofre nesta biblioteca (o mesmo formato e o mesmo resultado do Windows): cada PDF vira `.prumo`,
    /// conferido antes de o original ser apagado; os metadados vão para `.prumo/biblioteca.prumo`, o texto extraído
    /// e os resumos passam a ser cifrados e as versões para desfazer (em texto comum) são apagadas.
    /// Devolve quantos PDFs cifrou. Se algo falhar no meio, o cofre já está ligado e os PDFs que faltam são
    /// cifrados na próxima leitura da pasta.
    func migrateToVault(_ prepared: PrumoVault, progress: @escaping (Int, Int, String) -> Void) async throws -> Int {
        guard vault == nil else { throw UserFacingError(L("O cofre já está ligado nesta biblioteca.")) }
        let master = try prepared.masterCopy()
        let metaDir = vaultMetaDir
        try fm.createDirectory(at: metaDir, withIntermediateDirectories: true)
        let keyfile = PrumoVault.keyfileURL(metaDir: metaDir)
        if fm.fileExists(atPath: keyfile.path) {
            throw UserFacingError(L("Esta pasta já tem um cofre do Prumo. Destranque-o com a senha dele."))
        }
        reload()
        let list = items
        try fm.copyItem(at: prepared.keyfile, to: keyfile)
        try? fm.removeItem(at: prepared.keyfile.deletingLastPathComponent())
        prepared.lockNow()
        let v = try PrumoVault.load(keyfile)
        guard v.unlock(master: master) else { throw PrumoVault.damaged }
        analysisTask?.cancel()
        vault = v
        vaultLocked = false
        VaultWorkspace.shared.set(v)
        let oldShared = vaultMetaDir.appendingPathComponent("library.json")
        var done = 0
        for (k, it) in list.enumerated() {
            progress(k + 1, list.count, it.name)
            let src = it.fileURL
            let dest = uniqueURL(folder: it.folder, baseName: it.name)
            let name = src.lastPathComponent
            let stem = it.name
            let meta: [String: Any] = ["name": name, "modified": Int(it.modified.timeIntervalSince1970),
                                       "added": Int((it.meta.added ?? Date()).timeIntervalSince1970)]
            try await Task.detached(priority: .userInitiated) {
                let data = try Data(contentsOf: src)
                let sealed = try v.seal(data, meta: meta)
                guard (try? v.open(sealed).data) == data else {
                    throw UserFacingError(LF("Não foi possível conferir a cópia cifrada de “{}”. Nada foi apagado.", stem))
                }
                try sealed.write(to: dest, options: .atomic)
                try FileManager.default.removeItem(at: src)
            }.value
            BackupPolicy.apply(to: dest)
            metas[it.id]?.path = relativePath(of: dest)
            metas[it.id]?.hasUndo = false
            done += 1
        }
        sealStrays()
        // texto extraído: cifrado; versões para desfazer (texto comum): apagadas
        for f in (try? fm.contentsOfDirectory(at: textCacheDir, includingPropertiesForKeys: nil)) ?? [] {
            guard let raw = try? Data(contentsOf: f), !raw.starts(with: Data("PRL1".utf8)) else { continue }
            if let sealed = try? v.sealLocal(raw, purpose: "texto") { try? sealed.write(to: f, options: .atomic) }
            else { try? fm.removeItem(at: f) }
        }
        for f in (try? fm.contentsOfDirectory(at: versionsDir, includingPropertiesForKeys: nil)) ?? [] {
            try? fm.removeItem(at: f)
        }
        Summary.convertStores(root: root, vault: v, seal: true)
        ThumbnailCache.shared.clear()
        texts = [:]
        diskStamp = nil
        diskEntries = [:]
        saveMeta()
        try? fm.removeItem(at: oldShared)
        reload()
        return done
    }

    /// Confere a senha do cofre sem mexer no cofre aberto (para desligar o cofre e ligar o Face ID).
    func checkVaultPassword(_ password: String) async throws -> Bool {
        guard let v = vault else { return false }
        let keyfile = v.keyfile
        return try await Task.detached(priority: .userInitiated) { () throws -> Bool in
            try PrumoVault.load(keyfile).unlock(password: password)
        }.value
    }

    /// Desliga o cofre (o caminho inverso de migrateToVault, como no Windows): cada `.prumo` volta a ser PDF,
    /// conferido (SHA-256) antes de o `.prumo` ser apagado; os metadados voltam para `.prumo/library.json`, o
    /// texto extraído e os resumos voltam a texto comum e, no fim, o arquivo de chaves é apagado. Se algo falhar
    /// no meio, o cofre continua ligado e os PDFs já decifrados voltam a ser cifrados na próxima leitura.
    func migrateFromVault(progress: @escaping (Int, Int, String) -> Void) async throws -> Int {
        guard let v = vault else { return 0 }
        guard v.isUnlocked else { throw PrumoVault.locked }
        unsealing = true
        defer { unsealing = false }
        reload()
        analysisTask?.cancel()
        var targets: [(src: URL, folder: String, id: String?)] = items.map { (src: $0.fileURL, folder: $0.folder, id: Optional($0.id)) }
        let known = Set(targets.map { $0.src.standardizedFileURL.path })
        if let en = fm.enumerator(at: root, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsPackageDescendants]) {
            for case let url as URL in en {
                let name = url.lastPathComponent
                if name.hasPrefix(".") {
                    if (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true { en.skipDescendants() }
                    continue
                }
                if url.pathExtension.lowercased() == PrumoVault.ext, !known.contains(url.standardizedFileURL.path),
                   PrumoVault.isSealed(url: url) {
                    targets.append((url, (relativePath(of: url) as NSString).deletingLastPathComponent, nil))
                }
            }
        }
        var done = 0
        for (k, t) in targets.enumerated() {
            let stem = t.src.deletingPathExtension().lastPathComponent
            progress(k + 1, targets.count, stem)
            let dest = uniqueURL(folder: t.folder, baseName: stem, ext: "pdf")
            let src = t.src
            try await Task.detached(priority: .userInitiated) {
                let fm = FileManager.default
                let (data, meta) = try v.open(try Data(contentsOf: src))
                let part = dest.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString).part")
                try data.write(to: part)
                guard (try? Data(contentsOf: part)).map({ SHA256.hash(data: $0) == SHA256.hash(data: data) }) == true else {
                    try? fm.removeItem(at: part)
                    throw UserFacingError(LF("Não foi possível conferir a cópia decifrada de “{}”. Nada foi apagado.", stem))
                }
                try fm.moveItem(at: part, to: dest)
                if let m = meta["modified"] as? Int, m > 0 {
                    try? fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: TimeInterval(m))], ofItemAtPath: dest.path)
                }
                try fm.removeItem(at: src)
            }.value
            BackupPolicy.apply(to: dest)
            if let id = t.id {
                metas[id]?.path = relativePath(of: dest)
                metas[id]?.hasUndo = false
            }
            done += 1
        }
        for f in (try? fm.contentsOfDirectory(at: textCacheDir, includingPropertiesForKeys: nil)) ?? [] {
            guard let raw = try? Data(contentsOf: f), raw.starts(with: Data("PRL1".utf8)) else { continue }
            if let plain = try? v.openLocal(raw, purpose: "texto") { try? plain.write(to: f, options: .atomic) }
            else { try? fm.removeItem(at: f) }
        }
        for f in (try? fm.contentsOfDirectory(at: versionsDir, includingPropertiesForKeys: nil)) ?? [] {
            try? fm.removeItem(at: f)
        }
        Summary.convertStores(root: root, vault: v, seal: false)
        let sealedShared = vaultMetaDir.appendingPathComponent("biblioteca.prumo")
        VaultDeviceKey.remove(v.vaultID)
        vault = nil
        vaultLocked = false
        VaultWorkspace.shared.set(nil)
        ThumbnailCache.shared.clear()
        texts = [:]
        diskStamp = nil
        diskEntries = [:]
        saveMeta()
        try? fm.removeItem(at: sealedShared)
        try? fm.removeItem(at: v.keyfile)
        v.lockNow()
        reload()
        return done
    }

    // MARK: - Somente para demonstração e testes

    func wipeEverything() {
        analysisTask?.cancel()
        for dir in [root, supportDir, textCacheDir] {
            if let contents = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) {
                for url in contents { try? fm.removeItem(at: url) }
            }
        }
        try? fm.createDirectory(at: versionsDir, withIntermediateDirectories: true)
        metas = [:]
        texts = [:]
        reload()
    }
}
