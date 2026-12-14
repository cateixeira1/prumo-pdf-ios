import Foundation
import LocalAuthentication
import UIKit
import PDFKit
import SwiftUI

// MARK: - Senha no PDF

extension Library {
    /// Cópia do PDF com senha, na criptografia padrão de PDF (AES-256, revisão 6, como no Windows): abre em
    /// qualquer leitor com a senha. A cifra é feita na memória (PDFEncryption); a cópia sem senha não passa
    /// pelo disco. Desde a 1.17.2: antes, o PDFKit gravava AES-128.
    func protect(_ item: PDFItem, password: String) throws -> PDFItem {
        guard !password.isEmpty else { throw UserFacingError(L("Digite uma senha.")) }
        // As regras valem aqui também, não só na tela (12+ caracteres, letras, sem sequências).
        if let problem = VaultPassword.problem(password) { throw UserFacingError(problem) }
        guard let doc = PDFDocument(url: item.url) else { throw UserFacingError(L("Não foi possível abrir o PDF.")) }
        if doc.isEncrypted || doc.isLocked { throw UserFacingError(L("Este PDF já tem senha.")) }
        let sealed = try Self.sealed(original: item.url, document: doc, password: password)
        // save grava direto na biblioteca (cifrado de novo, se o cofre estiver ligado)
        return try save(newData: sealed, name: LF("{} - protegido", item.name), folder: item.folder)
    }

    /// O PDF cifrado com AES-256, conferido antes de ser entregue: abre com a senha, não abre sem ela e tem
    /// as mesmas páginas. Se o arquivo original tiver uma estrutura que o leitor do Prumo não entende, o PDF
    /// é regravado pelo PDFKit (na memória, sem senha) e cifrado a partir dessa versão. Nunca volta para
    /// AES-128.
    nonisolated static func sealed(original url: URL, document doc: PDFDocument, password: String) throws -> Data {
        let failed = UserFacingError(L("Não foi possível gravar o PDF protegido."))
        var attempts: [() throws -> Data] = [{ try Data(contentsOf: url) }]
        attempts.append {
            guard let rewritten = doc.dataRepresentation() else { throw failed }
            return rewritten
        }
        for source in attempts {
            guard let plain = try? source(),
                  let sealed = try? PDFEncryption.encrypt(plain, password: password),
                  check(sealed, password: password, pages: doc.pageCount) else { continue }
            return sealed
        }
        throw failed
    }

    /// Conferência do PDF cifrado pelo próprio PDFKit (o mesmo leitor do app Arquivos).
    nonisolated static func check(_ sealed: Data, password: String, pages: Int) -> Bool {
        guard let doc = PDFDocument(data: sealed), doc.isEncrypted, doc.isLocked else { return false }
        guard doc.unlock(withPassword: password) else { return false }
        return doc.pageCount == pages
    }

    /// Cópia sem senha (com a senha atual), para fazer OCR, organizar páginas etc.
    func unprotect(_ item: PDFItem, password: String) throws -> PDFItem {
        guard let doc = PDFDocument(url: item.url) else { throw UserFacingError(L("Não foi possível abrir o PDF.")) }
        guard doc.unlock(withPassword: password) else { throw UserFacingError(L("Senha incorreta.")) }
        // Copia as páginas para um documento novo: ele é gravado sem criptografia.
        let plain = PDFDocument()
        for i in 0..<doc.pageCount {
            if let page = doc.page(at: i)?.copy() as? PDFPage { plain.insert(page, at: plain.pageCount) }
        }
        let stripped = AppLanguages.stripSuffix(item.name, template: "{} - protegido")   // i18n: em qualquer idioma
        let base = stripped != item.name ? stripped : LF("{} - sem senha", item.name)
        let tmp = newTempURL()
        guard plain.write(to: tmp) else {
            try? FileManager.default.removeItem(at: tmp)
            throw UserFacingError(L("Não foi possível gravar a cópia sem senha."))
        }
        return try adopt(fileAt: tmp, name: base, folder: item.folder)
    }

    nonisolated static func checkPassword(_ url: URL, _ password: String) -> Bool {
        guard let doc = PDFDocument(url: url) else { return false }
        return !doc.isLocked || doc.unlock(withPassword: password)
    }
}

// MARK: - Trava do app (Face ID, Touch ID ou o código do iPhone)

@MainActor
final class AppLock: ObservableObject {
    static let shared = AppLock()
    static let enabledKey = "appLockEnabled"

    @Published private(set) var locked: Bool
    @Published var lastError: String?

    var enabled: Bool { UserDefaults.standard.bool(forKey: Self.enabledKey) }

    init() {
        locked = UserDefaults.standard.bool(forKey: Self.enabledKey) && !DemoSeeder.isActive
    }

    /// "Face ID", "Touch ID" ou "código do iPhone", conforme o aparelho.
    static var methodName: String {
        let ctx = LAContext()
        _ = ctx.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil)
        switch ctx.biometryType {
        case .faceID: return "Face ID"
        case .touchID: return "Touch ID"
        case .opticID: return "Optic ID"
        default: return L("código do iPhone")
        }
    }

    static var available: Bool {
        LAContext().canEvaluatePolicy(.deviceOwnerAuthentication, error: nil)
    }

    func lock() {
        if enabled { locked = true }
    }

    /// A senha do cofre (ou o Face ID dele) já foi pedida: não pede a trava de novo.
    func unlockedByVault() {
        locked = false
        lastError = nil
    }

    private var prompting = false

    /// Pede Face ID (ou o código do iPhone, se a biometria falhar). `automatic`: pedido feito pelo app
    /// (ao voltar para ele), não pelo botão. Só acontece com o app ativo na tela: pedir antes disso
    /// (quando a tela bloqueada aparece, ao sair do app) dava o erro "LocalAuthentication -6".
    func unlock(automatic: Bool = false) async {
        guard locked, !prompting else { return }
        if automatic && UIApplication.shared.applicationState != .active { return }
        prompting = true
        defer { prompting = false }
        let ctx = LAContext()
        ctx.localizedCancelTitle = L("Cancelar")
        do {
            let ok = try await ctx.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: L("Desbloquear o Prumo PDF"))
            if ok {
                locked = false
                lastError = nil
            }
        } catch {
            lastError = Self.message(for: error, automatic: automatic)
        }
    }

    /// Mensagem para mostrar (ou nada, quando não é um problema de verdade: cancelou, o sistema interrompeu,
    /// o app saiu da tela).
    static func message(for error: Error, automatic: Bool) -> String? {
        guard let e = error as? LAError else { return automatic ? nil : error.localizedDescription }
        switch e.code {
        case .userCancel, .systemCancel, .appCancel, .notInteractive, .userFallback:
            return nil
        case .biometryNotAvailable:
            return automatic ? nil : LF("O {} não está disponível agora. Tente de novo em instantes.", methodName)
        case .biometryLockout:
            return LF("O {} foi bloqueado por muitas tentativas. Toque em Desbloquear e use o código do iPhone.", methodName)
        case .authenticationFailed:
            return L("Não foi possível confirmar. Tente de novo.")
        case .passcodeNotSet:
            return L("Configure um código no iPhone (Ajustes › Face ID e Código) para usar o bloqueio.")
        default:
            return automatic ? nil : e.localizedDescription
        }
    }

    /// Liga ou desliga a trava (pede a autenticação antes, para confirmar que funciona neste aparelho).
    func setEnabled(_ on: Bool) async -> Bool {
        guard on != enabled else { return true }
        let ctx = LAContext()
        var err: NSError?
        guard ctx.canEvaluatePolicy(.deviceOwnerAuthentication, error: &err) else {
            lastError = L("Este iPhone não tem Face ID, Touch ID nem código configurado.")
            return false
        }
        do {
            let reason = on ? L("Ligar o bloqueio do Prumo PDF") : L("Desligar o bloqueio do Prumo PDF")
            guard try await ctx.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason) else { return false }
        } catch {
            return false
        }
        UserDefaults.standard.set(on, forKey: Self.enabledKey)
        locked = false
        return true
    }
}

/// Tela que cobre o app enquanto ele está travado.
struct LockView: View {
    @ObservedObject var lock: AppLock
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        VStack(spacing: 18) {
            // Logo, cadeado e botão ficam abaixo do meio da tela (mais perto do polegar).
            Spacer()
            Spacer()
            Image("AppLogo")
                .resizable()
                .interpolation(.high)
                .frame(width: 84, height: 84)
                .clipShape(RoundedRectangle(cornerRadius: 19, style: .continuous))
                .shadow(color: .black.opacity(0.18), radius: 6, y: 2)
                .accessibilityLabel("Prumo PDF")
            Image(systemName: "lock.fill")
                .font(.system(size: 34, weight: .semibold))
                .foregroundStyle(Theme.purple)
                .accessibilityHidden(true)
            Text("Prumo PDF está bloqueado")
                .font(.system(size: 22, weight: .bold))
                .foregroundStyle(Theme.text)
                .multilineTextAlignment(.center)
            if let e = lock.lastError {
                Text(e).font(.footnote).foregroundStyle(Theme.red).multilineTextAlignment(.center).padding(.horizontal)
            }
            PrimaryButton(title: LF("Desbloquear com {}", AppLock.methodName), color: Theme.blue) {
                Task { await lock.unlock() }
            }
            .padding(.horizontal, 40)
            Spacer()
            Text("Color Software")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(Theme.secondaryText)
                .padding(.bottom, 16)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Theme.background.ignoresSafeArea())
        .task { if !DemoSeeder.isActive { await lock.unlock(automatic: true) } }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active && !DemoSeeder.isActive { Task { await lock.unlock(automatic: true) } }
        }
    }
}
