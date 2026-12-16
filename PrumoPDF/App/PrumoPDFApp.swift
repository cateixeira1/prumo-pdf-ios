import SwiftUI
import UIKit

@main
struct PrumoPDFApp: App {
    @StateObject private var library = Library.shared
    @StateObject private var flow = AppFlow.shared
    @StateObject private var jobs = JobCenter.shared
    @StateObject private var appLock = AppLock.shared
    @StateObject private var cover = CoverWindow.shared
    @Environment(\.scenePhase) private var scenePhase
    @State private var leftAt: Date?
    /// O cofre devia ter trancado, mas um OCR estava rodando: tranca quando ele terminar (se o app não voltou).
    @State private var lockPending = false

    /// Tranca o cofre, se ele estiver aberto e nenhum OCR estiver rodando (o OCR grava no cofre ao terminar).
    private func lockVaultIfIdle() {
        guard let v = library.vault, v.isUnlocked, !DemoSeeder.isActive else { return }
        guard jobs.running == nil else {
            lockPending = true
            return
        }
        lockPending = false
        CoverWindow.dismissSheets()
        flow.popToRoot()
        library.lockVault()
    }

    private func updateCover() {
        cover.update(library: library, flow: flow, appLock: appLock)
    }

    /// Com o cofre ou a trava ligados, a foto da tela que o iOS guarda ao sair do app não pode mostrar documentos.
    private var needsPrivacyCover: Bool {
        !DemoSeeder.isActive && (library.vault != nil || appLock.enabled)
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(library)
                .environmentObject(flow)
                .environmentObject(jobs)
                .onAppear {
                    updateCover()
                    PrivatePasteboard.startGuard()     // cópias do menu do sistema ficam só neste aparelho
                }
                .onChange(of: library.vaultLocked) { _, locked in
                    updateCover()
                    if !locked { flow.processPendingIncoming(library: library) }
                }
                .onChange(of: appLock.locked) { _, _ in updateCover() }
                .onChange(of: jobs.running == nil) { _, idle in
                    if idle && lockPending && scenePhase != .active { lockVaultIfIdle() }
                }
                .onReceive(NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification)) { _ in
                    if needsPrivacyCover {
                        cover.privacy = true
                        updateCover()
                    }
                }
                .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
                    cover.privacy = false
                    updateCover()
                }
                .onReceive(NotificationCenter.default.publisher(for: UIApplication.protectedDataWillBecomeUnavailableNotification)) { _ in
                    // iPhone bloqueado: as cópias decifradas ficam ilegíveis (proteção completa); o cofre tranca.
                    lockVaultIfIdle()
                }
                .onOpenURL { url in
                    flow.handleIncoming(url: url, library: library)
                }
                .task {
                    // Biblioteca na nuvem: o que o Windows muda aparece aqui com o app aberto.
                    while !Task.isCancelled {
                        try? await Task.sleep(nanoseconds: 20_000_000_000)
                        if scenePhase == .active && !library.isLocal && !DemoSeeder.isActive { library.reload() }
                    }
                }
        }
        .onChange(of: scenePhase) { _, phase in
            // Arquivos podem ter sido adicionados ou apagados pelo app Arquivos.
            if phase == .active {
                lockPending = false
                if let left = leftAt {
                    leftAt = nil
                    if Date().timeIntervalSince(left) >= Double(VaultAutoLock.minutes * 60) { lockVaultIfIdle() }
                }
            }
            if phase == .active && !DemoSeeder.isActive { library.reload() }
            // Ao sair do app (segundo plano), trava; ao voltar, pede Face ID.
            if phase == .background {
                appLock.lock()
                leftAt = Date()
                if VaultAutoLock.minutes == 0 { lockVaultIfIdle() }
            }
        }
    }
}
