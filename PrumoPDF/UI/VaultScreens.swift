import SwiftUI
import UIKit
import UniformTypeIdentifiers

// MARK: - Regras da senha do cofre (as mesmas do Windows: app/passwords.py)

enum VaultPassword {
    static let minLength = 12
    static let minDistinct = 6
    static let maxRun = 5
    private static let alphabet = Array("abcdefghjkmnpqrstuvwxyz23456789")
    private static let keyboardRows = ["qwertyuiop", "asdfghjkl", "zxcvbnm", "1234567890"]

    /// Maior trecho de caracteres repetidos (aaaa), em sequência (abcd, 4321) ou vizinhos no teclado (qwer).
    static func longestRun(_ pw: String) -> Int {
        let s = Array(pw.lowercased())
        guard !s.isEmpty else { return 0 }
        func scalar(_ c: Character) -> Int { Int(c.unicodeScalars.first?.value ?? 0) }
        let steps: [(Character, Character) -> Bool] = [
            { $0 == $1 },
            { scalar($1) - scalar($0) == 1 },
            { scalar($0) - scalar($1) == 1 },
            { a, b in keyboardRows.contains { $0.contains(String([a, b])) || $0.contains(String([b, a])) } },
        ]
        var best = 1
        for ok in steps {
            var run = 1
            for i in 1..<s.count {
                run = ok(s[i - 1], s[i]) ? run + 1 : 1
                best = max(best, run)
            }
        }
        return best
    }

    /// Motivo para recusar a senha, ou nil se ela pode ser usada.
    static func problem(_ pw: String) -> String? {
        if pw.count < minLength { return L("Use pelo menos 12 caracteres, ou toque em Gerar senha.") }
        if !pw.contains(where: { $0.isLetter }) {
            return L("Use também letras: só números costuma ser data, telefone ou documento.")
        }
        if Set(pw.lowercased()).count < minDistinct { return L("Senha repetitiva demais: use caracteres mais variados.") }
        if longestRun(pw) >= maxRun { return L("Evite sequências como 12345, abcde ou qwert.") }
        return nil
    }

    /// Senha aleatória, como hb7kq-3mzra-tw9pe-xc4nd (cerca de 99 bits).
    static func generate() -> String {
        while true {
            var rng = SystemRandomNumberGenerator()
            let groups = (0..<4).map { _ in String((0..<5).map { _ in alphabet.randomElement(using: &rng)! }) }
            let pw = groups.joined(separator: "-")
            if problem(pw) == nil { return pw }
        }
    }
}

/// Tentativas erradas: 5 livres; depois 5 s, 10 s... até 5 min (como a trava do Windows).
enum VaultThrottle {
    private static let failuresKey = "vaultFailures"
    private static let untilKey = "vaultWaitUntil"
    static let freeTries = 5
    static let firstWait = 5.0
    static let maxWait = 300.0

    /// Texto da espera, se ainda for preciso esperar.
    static func waiting() -> String? {
        let until = UserDefaults.standard.double(forKey: untilKey)
        let now = Date().timeIntervalSince1970
        guard now < until else { return nil }
        return LF("Muitas tentativas. Tente de novo em {} s.", Int(until - now) + 1)
    }

    static func succeeded() {
        UserDefaults.standard.set(0, forKey: failuresKey)
        UserDefaults.standard.set(0, forKey: untilKey)
    }

    /// Conta um erro; devolve o texto para mostrar.
    static func failed() -> String {
        let fails = UserDefaults.standard.integer(forKey: failuresKey) + 1
        UserDefaults.standard.set(fails, forKey: failuresKey)
        guard fails >= freeTries else { return L("Senha incorreta.") }
        let wait = min(maxWait, firstWait * pow(2, Double(fails - freeTries)))
        UserDefaults.standard.set(Date().timeIntervalSince1970 + wait, forKey: untilKey)
        return LF("Senha incorreta. Aguarde {} s para tentar de novo.", Int(wait))
    }
}

/// Quando o cofre tranca sozinho: ao sair do app (0) ou depois de alguns minutos fora dele.
enum VaultAutoLock {
    static let key = "vaultLockAfterMinutes"
    static let options = [0, 1, 5, 15]
    static var minutes: Int { UserDefaults.standard.object(forKey: key) as? Int ?? 5 }

    static func label(_ m: Int) -> String {
        m == 0 ? L("Ao sair do app") : LN(m, "Depois de 1 minuto fora do app", "Depois de {} minutos fora do app")
    }
}

// MARK: - Tela do cofre trancado

struct VaultUnlockView: View {
    @EnvironmentObject private var library: Library
    @EnvironmentObject private var flow: AppFlow
    @Environment(\.scenePhase) private var scenePhase
    @State private var password = ""
    @State private var recovery = ""
    @State private var useRecovery = false
    @State private var working = false
    @State private var message: String?
    @State private var triedFaceID = false
    @FocusState private var focused: Bool

    private var faceIDReady: Bool {
        guard let v = library.vault else { return false }
        return VaultDeviceKey.has(v.vaultID)
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                Spacer(minLength: 40)
                Image(systemName: "lock.shield.fill")
                    .font(.system(size: 46, weight: .semibold))
                    .foregroundStyle(Theme.purple)
                    .accessibilityHidden(true)
                if let problem = library.vaultProblem {
                    Text("Não foi possível abrir o cofre")
                        .font(.system(size: 22, weight: .bold)).foregroundStyle(Theme.text)
                        .multilineTextAlignment(.center)
                    Text(problem).font(.system(size: 14)).foregroundStyle(Theme.red).multilineTextAlignment(.center)
                    PrimaryButton(title: L("Tentar de novo"), color: Theme.blue) {
                        library.detectVault()
                        library.reload()
                    }
                } else {
                    Text("O cofre está trancado")
                        .font(.system(size: 22, weight: .bold)).foregroundStyle(Theme.text)
                        .multilineTextAlignment(.center)
                    Text("Os PDFs desta biblioteca estão cifrados. Digite a senha do cofre (a mesma do Prumo para Windows, se a biblioteca estiver na nuvem).")
                        .font(.system(size: 14)).foregroundStyle(Theme.secondaryText).multilineTextAlignment(.center)
                    if useRecovery {
                        TextField(L("Chave de recuperação"), text: $recovery, axis: .vertical)
                            .font(.system(size: 16, design: .monospaced))
                            .textInputAutocapitalization(.characters)
                            .autocorrectionDisabled()
                            .focused($focused)
                            .padding(12)
                            .background(RoundedRectangle(cornerRadius: 10).fill(Theme.tile))
                    } else {
                        SecureField(L("Senha do cofre"), text: $password)
                            .textContentType(.password)
                            .focused($focused)
                            .submitLabel(.go)
                            .onSubmit { unlock() }
                            .padding(12)
                            .background(RoundedRectangle(cornerRadius: 10).fill(Theme.tile))
                    }
                    if let message {
                        Text(message).font(.system(size: 13, weight: .semibold)).foregroundStyle(Theme.red)
                            .multilineTextAlignment(.center)
                    }
                    if working {
                        ProgressView().padding(.vertical, 6)
                    } else {
                        PrimaryButton(title: L("Destrancar"), color: Theme.purple,
                                      enabled: !(useRecovery ? recovery : password).isEmpty) { unlock() }
                    }
                    if faceIDReady && !useRecovery {
                        Button(LF("Destrancar com {}", AppLock.methodName)) { Task { await unlockWithDevice() } }
                            .font(.system(size: 16, weight: .semibold))
                    }
                    Button(useRecovery ? L("Usar a senha") : L("Esqueci a senha: usar a chave de recuperação")) {
                        useRecovery.toggle()
                        message = nil
                    }
                    .font(.system(size: 14))
                }
                if !library.isLocal {
                    Button("Usar a biblioteca deste iPhone (sem a nuvem)") {
                        do { try library.useLocalStorage(bringCloud: false) } catch { flow.show(error: error) }
                    }
                    .font(.system(size: 13))
                    .foregroundStyle(Theme.secondaryText)
                    .padding(.top, 8)
                }
                Spacer(minLength: 20)
            }
            .padding(.horizontal, 28)
            .frame(maxWidth: 520)
            .frame(maxWidth: .infinity)
        }
        .background(Theme.background.ignoresSafeArea())
        .task {
            if faceIDReady, !triedFaceID, !DemoSeeder.isActive {
                triedFaceID = true
                await unlockWithDevice()
            }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background { triedFaceID = false; password = ""; recovery = "" }
        }
    }

    private func unlock() {
        guard !working, let v = library.vault else { return }
        if let wait = VaultThrottle.waiting() { message = wait; return }
        let secret = useRecovery ? recovery : password
        let byRecovery = useRecovery
        working = true
        message = nil
        Task {
            let result: Result<Bool, Error> = await Task.detached(priority: .userInitiated) { () -> Result<Bool, Error> in
                do {
                    let ok = try byRecovery ? v.unlock(recovery: secret) : v.unlock(password: secret)
                    return .success(ok)
                }
                catch { return .failure(error) }
            }.value
            working = false
            switch result {
            case .success(true):
                VaultThrottle.succeeded()
                password = ""
                recovery = ""
                AppLock.shared.unlockedByVault()
                library.vaultUnlocked()
                if byRecovery {
                    flow.toast(L("Cofre destrancado com a chave de recuperação. Se esqueceu a senha, crie outra em Ajustes › Cofre."))
                }
            case .success(false):
                message = byRecovery ? L("A chave de recuperação não abre este cofre.") : VaultThrottle.failed()
                if byRecovery { _ = VaultThrottle.failed() }
            case .failure(let error):
                message = (error as? UserFacingError)?.message ?? error.localizedDescription
            }
        }
    }

    private func unlockWithDevice() async {
        guard let v = library.vault, UIApplication.shared.applicationState == .active else { return }
        let id = v.vaultID
        let reason = L("Destrancar o cofre do Prumo")
        let master = await Task.detached(priority: .userInitiated) { VaultDeviceKey.load(id, reason: reason) }.value
        guard let master else { focused = true; return }
        if v.unlock(master: master) {
            VaultThrottle.succeeded()
            AppLock.shared.unlockedByVault()
            library.vaultUnlocked()
        } else {
            VaultDeviceKey.remove(id)            // chave antiga (o cofre foi recriado): usa a senha
            message = LF("O {} deixou de valer para este cofre. Digite a senha.", AppLock.methodName)
            focused = true
        }
    }
}

// MARK: - Ajustes › Cofre

struct VaultSettingsSection: View {
    @EnvironmentObject private var library: Library
    @EnvironmentObject private var flow: AppFlow
    @AppStorage(VaultAutoLock.key) private var lockAfter = 5
    @State private var showSetup = false
    @State private var showChangePassword = false
    @State private var showNewRecovery = false
    @State private var showDisable = false
    @State private var showDeviceKey = false
    @State private var deviceKey = false

    var body: some View {
        SectionTitle(text: L("Cofre"))
        TileCard {
            VStack(alignment: .leading, spacing: 10) {
                if let v = library.vault {
                    Label("Cofre ligado", systemImage: "lock.shield.fill")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(Theme.green)
                    Text("Os PDFs desta biblioteca ficam cifrados (AES-256) na pasta e na nuvem. O Prumo do Windows abre o mesmo cofre com a mesma senha. Fora do Prumo, os arquivos .prumo não abrem: para mandar um PDF a alguém, use Compartilhar na tela dele.")
                        .font(.system(size: 13)).foregroundStyle(Theme.secondaryText)
                    PrimaryButton(title: L("Trancar agora"), color: Theme.purple) {
                        CoverWindow.dismissSheets()
                        flow.popToRoot()
                        library.lockVault()
                    }
                    if VaultDeviceKey.biometryAvailable {
                        Toggle(isOn: $deviceKey) {
                            Text(LF("Destrancar com {}", AppLock.methodName))
                                .font(.system(size: 15, weight: .semibold)).foregroundStyle(Theme.text)
                        }
                        .onChange(of: deviceKey) { _, on in setDeviceKey(on, vault: v) }
                        Text(LF("A chave do cofre fica guardada só neste iPhone e só sai com o {}: o código do iPhone não abre o cofre. A senha continua valendo.", AppLock.methodName))
                            .font(.system(size: 13)).foregroundStyle(Theme.secondaryText)
                    }
                    Picker(selection: $lockAfter) {
                        ForEach(VaultAutoLock.options, id: \.self) { Text(verbatim: VaultAutoLock.label($0)).tag($0) }
                    } label: {
                        Text("Trancar sozinho").font(.system(size: 15, weight: .semibold)).foregroundStyle(Theme.text)
                    }
                    Text("O cofre também tranca quando o iPhone é bloqueado.")
                        .font(.system(size: 13)).foregroundStyle(Theme.secondaryText)
                    HStack(spacing: 10) {
                        Button("Mudar a senha…") { showChangePassword = true }
                        Button("Nova chave de recuperação…") { showNewRecovery = true }
                    }
                    .buttonStyle(.bordered)
                    .font(.system(size: 14, weight: .semibold))
                    Button(role: .destructive) { showDisable = true } label: {
                        Text("Desligar o cofre…").font(.system(size: 15, weight: .semibold))
                    }
                    .buttonStyle(.bordered)
                    .tint(Theme.red)
                } else {
                    Text("Com o cofre, cada PDF da biblioteca fica cifrado (AES-256). Sem a senha, ninguém lê os documentos: nem quem pegar o iPhone desbloqueado, nem quem tiver acesso à pasta ou à conta da nuvem. É o mesmo cofre do Prumo para Windows.")
                        .font(.system(size: 13)).foregroundStyle(Theme.text)
                    PrimaryButton(title: L("Ligar o cofre…"), color: Theme.purple) { showSetup = true }
                }
            }
        }
        .onAppear { deviceKey = library.vault.map { VaultDeviceKey.has($0.vaultID) } ?? false }
        .sheet(isPresented: $showSetup) { VaultSetupSheet().interactiveDismissDisabled() }
        .sheet(isPresented: $showChangePassword) { VaultPasswordSheet(mode: .change) }
        .sheet(isPresented: $showNewRecovery) { VaultPasswordSheet(mode: .newRecovery) }
        .sheet(isPresented: $showDisable) { VaultPasswordSheet(mode: .disable).interactiveDismissDisabled() }
        .sheet(isPresented: $showDeviceKey, onDismiss: {
            deviceKey = library.vault.map { VaultDeviceKey.has($0.vaultID) } ?? false
        }) { VaultPasswordSheet(mode: .deviceKey) }
    }

    /// Ligar o Face ID pede a senha do cofre: com o cofre aberto e o iPhone na mão de outra pessoa (que talvez
    /// tenha cadastrado o próprio rosto com o código do iPhone), ela não ganha um jeito permanente de abrir o cofre.
    private func setDeviceKey(_ on: Bool, vault v: PrumoVault) {
        guard on != VaultDeviceKey.has(v.vaultID) else { return }
        if on {
            deviceKey = false
            showDeviceKey = true
        } else {
            VaultDeviceKey.remove(v.vaultID)
        }
    }
}

/// Campo de senha nova, com as regras e o botão Gerar senha.
struct VaultNewPasswordFields: View {
    @Binding var pw1: String
    @Binding var pw2: String
    @State private var visible = false

    var problem: String? {
        if let p = VaultPassword.problem(pw1) { return p }
        if pw1 != pw2 { return L("As senhas não são iguais.") }
        return nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Group {
                if visible {
                    TextField(L("Senha nova"), text: $pw1)
                    TextField(L("Repita a senha"), text: $pw2)
                } else {
                    SecureField(L("Senha nova"), text: $pw1)
                    SecureField(L("Repita a senha"), text: $pw2)
                }
            }
            .textContentType(.newPassword)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .padding(10)
            .background(RoundedRectangle(cornerRadius: 10).fill(Theme.background))
            HStack {
                Button("Gerar senha") {
                    let g = VaultPassword.generate()
                    pw1 = g
                    pw2 = g
                    visible = true
                }
                Spacer()
                Toggle(L("Mostrar"), isOn: $visible).fixedSize()
            }
            .font(.system(size: 14, weight: .semibold))
            if !pw1.isEmpty, let problem {
                Text(problem).font(.system(size: 13, weight: .medium)).foregroundStyle(Theme.red)
            } else if !pw1.isEmpty {
                Text("Senha aceita.").font(.system(size: 13, weight: .medium)).foregroundStyle(Theme.green)
            }
        }
    }
}

/// A chave de recuperação, para anotar. Só segue depois de a pessoa marcar que guardou.
struct VaultRecoveryKeyView: View {
    let code: String
    @Binding var saved: Bool
    @EnvironmentObject private var flow: AppFlow

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Chave de recuperação").font(.system(size: 17, weight: .semibold)).foregroundStyle(Theme.text)
            Text("Se você esquecer a senha, esta chave abre o cofre (no iPhone ou no Windows). Anote no papel ou guarde num gerenciador de senhas, longe do iPhone. Ela não aparece de novo.")
                .font(.system(size: 13)).foregroundStyle(Theme.secondaryText)
            Text(verbatim: code)
                .font(.system(size: 18, weight: .semibold, design: .monospaced))
                .textSelection(.enabled)
                .frame(maxWidth: .infinity)
                .padding(12)
                .background(RoundedRectangle(cornerRadius: 10).fill(Theme.background))
            Button("Copiar") {
                // some da área de transferência em 2 minutos e não vai para outros aparelhos
                UIPasteboard.general.setItems([[UTType.plainText.identifier: code]],
                                              options: [.localOnly: true, .expirationDate: Date().addingTimeInterval(120)])
                flow.toast(L("Chave copiada. Ela sai da área de transferência em 2 minutos."))
            }
            .buttonStyle(.bordered)
            Toggle(isOn: $saved) {
                Text("Guardei a chave de recuperação em lugar seguro")
                    .font(.system(size: 15, weight: .semibold)).foregroundStyle(Theme.text)
            }
        }
    }
}

/// Ligar o cofre: explicação, senha, chave de recuperação e a cifragem da biblioteca.
struct VaultSetupSheet: View {
    @EnvironmentObject private var library: Library
    @EnvironmentObject private var flow: AppFlow
    @Environment(\.dismiss) private var dismiss

    private enum Step { case intro, password, recovery, working }
    @State private var step = Step.intro
    @State private var pw1 = ""
    @State private var pw2 = ""
    @State private var prepared: PrumoVault?
    @State private var code = ""
    @State private var saved = false
    @State private var busy = false
    @State private var useDeviceKey = VaultDeviceKey.biometryAvailable
    @State private var progressText = ""
    @State private var progressValue = 0.0

    var body: some View {
        NavigationStack {
            Screen {
                switch step {
                case .intro: intro
                case .password: password
                case .recovery: recovery
                case .working: working
                }
            }
            .navigationTitle("Ligar o cofre")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if step != .working {
                    ToolbarItem(placement: .cancellationAction) { Button("Cancelar") { cancel() } }
                }
            }
        }
    }

    private var intro: some View {
        VStack(spacing: 12) {
            TileCard {
                VStack(alignment: .leading, spacing: 10) {
                    Text("Com o cofre, cada PDF da biblioteca fica cifrado (AES-256). Sem a senha, ninguém lê os documentos: nem quem pegar o iPhone desbloqueado, nem quem tiver acesso à pasta ou à conta da nuvem.")
                        .font(.system(size: 14)).foregroundStyle(Theme.text)
                    Text("Atenção:").font(.system(size: 14, weight: .semibold)).foregroundStyle(Theme.text)
                    Text("• Se você perder a senha e a chave de recuperação, os documentos ficam perdidos para sempre. Nem a Color Software consegue abrir.")
                    Text("• Os PDFs deixam de abrir direto no app Arquivos ou em outros apps: para mandar um PDF, use Compartilhar na tela dele.")
                    Text("• O Prumo para Windows abre o mesmo cofre, com a mesma senha, se a biblioteca estiver na mesma nuvem.")
                    Text("• A nuvem pode guardar versões antigas, sem cifra, dos arquivos de antes.")
                }
                .font(.system(size: 13.5))
                .foregroundStyle(Theme.secondaryText)
            }
            PrimaryButton(title: L("Continuar"), color: Theme.purple) { step = .password }
        }
    }

    private var password: some View {
        let fields = VaultNewPasswordFields(pw1: $pw1, pw2: $pw2)
        return VStack(spacing: 12) {
            TileCard {
                VStack(alignment: .leading, spacing: 10) {
                    Text("Esta senha abre o cofre, aqui e no Windows. Use 12 ou mais caracteres; uma frase longa é fácil de lembrar e difícil de adivinhar.")
                        .font(.system(size: 13.5)).foregroundStyle(Theme.text)
                    fields
                }
            }
            if busy {
                ProgressView()
            } else {
                PrimaryButton(title: L("Criar o cofre"), color: Theme.purple, enabled: fields.problem == nil) { create() }
            }
        }
    }

    private var recovery: some View {
        VStack(spacing: 12) {
            TileCard { VaultRecoveryKeyView(code: code, saved: $saved) }
            if VaultDeviceKey.biometryAvailable {
                TileCard {
                    Toggle(isOn: $useDeviceKey) {
                        Text(LF("Destrancar com {}", AppLock.methodName))
                            .font(.system(size: 15, weight: .semibold)).foregroundStyle(Theme.text)
                    }
                }
            }
            PrimaryButton(title: L("Cifrar a biblioteca"), color: Theme.purple, enabled: saved) { migrate() }
        }
    }

    private var working: some View {
        TileCard {
            VStack(alignment: .leading, spacing: 10) {
                Text("Cifrando a biblioteca…").font(.system(size: 16, weight: .semibold)).foregroundStyle(Theme.text)
                ProgressView(value: progressValue)
                Text(verbatim: progressText).font(.system(size: 13)).foregroundStyle(Theme.secondaryText)
                Text("Não feche o Prumo. Cada PDF é conferido antes de o original ser apagado.")
                    .font(.system(size: 13)).foregroundStyle(Theme.secondaryText)
            }
        }
    }

    private func create() {
        busy = true
        let pw = pw1
        Task {
            do {
                let r = try await library.prepareVault(password: pw)
                prepared = r.vault
                code = r.recovery
                pw1 = ""
                pw2 = ""
                step = .recovery
            } catch {
                flow.show(error: error)
            }
            busy = false
        }
    }

    private func migrate() {
        guard let prepared else { return }
        step = .working
        let device = useDeviceKey
        Task {
            do {
                var master: Data?
                if device { master = try? prepared.masterCopy() }
                let n = try await library.migrateToVault(prepared) { k, total, name in
                    progressValue = Double(k) / Double(max(total, 1))
                    progressText = LF("{} de {}: {}", k, total, name)
                }
                if let master, let v = library.vault { _ = VaultDeviceKey.save(master, vaultID: v.vaultID) }
                VaultThrottle.succeeded()
                flow.popToRoot()
                dismiss()
                flow.toast(LN(n, "Cofre ligado: 1 PDF cifrado.", "Cofre ligado: {} PDFs cifrados."))
            } catch {
                dismiss()
                flow.show(error: error)
            }
        }
    }

    private func cancel() {
        if let prepared {             // o cofre preparado ainda não foi usado: some
            prepared.lockNow()
            try? FileManager.default.removeItem(at: prepared.keyfile.deletingLastPathComponent())
        }
        dismiss()
    }
}

/// Mudar a senha, gerar outra chave de recuperação ou desligar o cofre: todos pedem a senha atual antes.
struct VaultPasswordSheet: View {
    enum Mode { case change, newRecovery, disable, deviceKey }
    let mode: Mode
    @EnvironmentObject private var library: Library
    @EnvironmentObject private var flow: AppFlow
    @Environment(\.dismiss) private var dismiss
    @State private var current = ""
    @State private var pw1 = ""
    @State private var pw2 = ""
    @State private var busy = false
    @State private var message: String?
    @State private var newCode: String?
    @State private var saved = false
    @State private var progressValue: Double?
    @State private var progressText = ""

    private var title: String {
        switch mode {
        case .change: return L("Mudar a senha do cofre")
        case .newRecovery: return L("Nova chave de recuperação")
        case .disable: return L("Desligar o cofre")
        case .deviceKey: return LF("Destrancar com {}", AppLock.methodName)
        }
    }

    private var buttonTitle: String {
        switch mode {
        case .disable: return L("Desligar o cofre")
        case .change: return L("Mudar a senha")
        case .newRecovery: return L("Gerar")
        case .deviceKey: return L("Ligar")
        }
    }

    var body: some View {
        NavigationStack {
            Screen {
                if let newCode {
                    TileCard { VaultRecoveryKeyView(code: newCode, saved: $saved) }
                    PrimaryButton(title: L("Concluir"), color: Theme.purple, enabled: saved) { dismiss() }
                } else if let progressValue {
                    TileCard {
                        VStack(alignment: .leading, spacing: 10) {
                            Text("Decifrando a biblioteca…").font(.system(size: 16, weight: .semibold)).foregroundStyle(Theme.text)
                            ProgressView(value: progressValue)
                            Text(verbatim: progressText).font(.system(size: 13)).foregroundStyle(Theme.secondaryText)
                        }
                    }
                } else {
                    form
                }
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if newCode == nil && progressValue == nil {
                    ToolbarItem(placement: .cancellationAction) { Button("Cancelar") { dismiss() } }
                }
            }
        }
    }

    @ViewBuilder private var form: some View {
        let fields = VaultNewPasswordFields(pw1: $pw1, pw2: $pw2)
        TileCard {
            VStack(alignment: .leading, spacing: 10) {
                switch mode {
                case .change:
                    Text("A senha nova passa a abrir o cofre, aqui e no Windows. Nenhum PDF é reescrito.")
                case .newRecovery:
                    Text("A chave de recuperação anterior deixa de abrir o cofre.")
                case .deviceKey:
                    Text(verbatim: LF("Digite a senha do cofre para destrancá-lo também com o {} neste iPhone.", AppLock.methodName))
                case .disable:
                    Text("Os PDFs voltam a ser arquivos PDF comuns, na mesma pasta: outros apps, quem pegar o iPhone desbloqueado e quem tiver acesso à pasta ou à conta da nuvem passam a conseguir lê-los. A senha e a chave de recuperação deixam de valer, aqui e no Windows.")
                        .foregroundStyle(Theme.red)
                }
                SecureField(L("Senha atual do cofre"), text: $current)
                    .textContentType(.password)
                    .padding(10)
                    .background(RoundedRectangle(cornerRadius: 10).fill(Theme.background))
                if mode == .change { fields }
                if let message {
                    Text(message).font(.system(size: 13, weight: .semibold)).foregroundStyle(Theme.red)
                }
            }
            .font(.system(size: 13.5))
            .foregroundStyle(Theme.text)
        }
        if busy {
            ProgressView()
        } else {
            PrimaryButton(title: buttonTitle,
                          color: mode == .disable ? Theme.red : Theme.purple,
                          enabled: !current.isEmpty && (mode != .change || fields.problem == nil)) { run() }
        }
    }

    private func run() {
        if let wait = VaultThrottle.waiting() { message = wait; return }
        busy = true
        message = nil
        let pw = current
        let newPw = pw1
        Task {
            defer { busy = false }
            do {
                guard try await library.checkVaultPassword(pw) else {
                    message = VaultThrottle.failed()
                    return
                }
                VaultThrottle.succeeded()
                guard let v = library.vault else { return }
                switch mode {
                case .change:
                    try await Task.detached(priority: .userInitiated) { try v.changePassword(newPw) }.value
                    dismiss()
                    flow.toast(L("Senha do cofre trocada."))
                case .newRecovery:
                    newCode = try v.newRecovery()
                case .deviceKey:
                    guard VaultDeviceKey.save(try v.masterCopy(), vaultID: v.vaultID) else {
                        message = L("Configure um código no iPhone (Ajustes › Face ID e Código) para usar o bloqueio.")
                        return
                    }
                    dismiss()
                    flow.toast(LF("{} ligado para o cofre.", AppLock.methodName))
                case .disable:
                    progressValue = 0
                    let n = try await library.migrateFromVault { k, total, name in
                        progressValue = Double(k) / Double(max(total, 1))
                        progressText = LF("{} de {}: {}", k, total, name)
                    }
                    flow.popToRoot()
                    dismiss()
                    flow.toast(LN(n, "Cofre desligado: 1 PDF decifrado.", "Cofre desligado: {} PDFs decifrados."))
                }
            } catch {
                progressValue = nil
                message = (error as? UserFacingError)?.message ?? error.localizedDescription
            }
        }
    }
}
