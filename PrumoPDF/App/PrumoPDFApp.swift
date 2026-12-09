import SwiftUI
import UIKit

@main
struct PrumoPDFApp: App {
    @StateObject private var library = Library.shared
    @StateObject private var flow = AppFlow.shared
    @StateObject private var jobs = JobCenter.shared
    @StateObject private var appLock = AppLock.shared
    @Environment(\.scenePhase) private var scenePhase
    @State private var leftAt: Date?

    /// Tranca o cofre, se ele estiver aberto e nenhum OCR estiver rodando (o OCR grava no cofre ao terminar).
    private func lockVaultIfIdle() {
        guard let v = library.vault, v.isUnlocked, jobs.running == nil, !DemoSeeder.isActive else { return }
        flow.popToRoot()
        library.lockVault()
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(library)
                .environmentObject(flow)
                .environmentObject(jobs)
                .overlay {
                    // O cofre trancado já pede a senha (ou o Face ID dele): a trava do app não aparece junto.
                    if library.vaultLocked {
                        VaultUnlockView().environmentObject(library).environmentObject(flow).transition(.opacity)
                    } else if appLock.locked || (DemoSeeder.isActive && DemoSeeder.startScreen == "lock") {
                        LockView(lock: appLock).transition(.opacity)
                    }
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
            if phase == .active, let left = leftAt {
                leftAt = nil
                if Date().timeIntervalSince(left) >= Double(VaultAutoLock.minutes * 60) { lockVaultIfIdle() }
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
