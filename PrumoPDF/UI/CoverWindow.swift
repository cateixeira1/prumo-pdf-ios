import SwiftUI
import UIKit

/// A capa que fica por cima de tudo, inclusive das folhas abertas (assinar, comprimir, leitor em tela cheia):
/// - cofre trancado (senha, chave de recuperação ou Face ID);
/// - trava do app (Face ID ao abrir);
/// - capa de privacidade ao sair do app: o iOS guarda uma foto da tela para a troca de apps, e com o cofre ou a
///   trava ligados essa foto não pode mostrar documentos.
/// Uma janela própria, acima das outras: um `.overlay` na tela principal ficava por baixo das folhas abertas.
@MainActor
final class CoverWindow: ObservableObject {
    static let shared = CoverWindow()

    /// O app saiu da frente (troca de apps, Central de Controle, Face ID): mostra só a capa.
    @Published var privacy = false
    private var window: UIWindow?

    var isShown: Bool { window != nil }

    func update(library: Library, flow: AppFlow, appLock: AppLock) {
        let demoLock = DemoSeeder.isActive && DemoSeeder.startScreen == "lock"
        if library.vaultLocked || appLock.locked || privacy || demoLock {
            show(library: library, flow: flow, appLock: appLock)
        } else {
            hide()
        }
    }

    private static var scene: UIWindowScene? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        return scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
    }

    private func show(library: Library, flow: AppFlow, appLock: AppLock) {
        guard window == nil, let scene = Self.scene else { return }
        let root = CoverRoot()
            .environmentObject(library)
            .environmentObject(flow)
            .environmentObject(appLock)
            .environmentObject(self)
        let host = UIHostingController(rootView: root)
        host.view.backgroundColor = Theme.backgroundUI
        let w = UIWindow(windowScene: scene)
        w.windowLevel = .alert + 1
        w.rootViewController = host
        w.makeKeyAndVisible()
        window = w
    }

    private func hide() {
        guard let w = window else { return }
        w.isHidden = true
        w.rootViewController = nil
        window = nil
        Self.scene?.windows.first { $0.windowLevel == .normal }?.makeKey()
    }

    /// Fecha as folhas abertas sobre a tela principal (ao trancar o cofre): o que estava nelas sai da memória.
    static func dismissSheets() {
        for w in scene?.windows ?? [] where w.windowLevel == .normal {
            w.rootViewController?.dismiss(animated: false)
        }
    }
}

/// O que a capa mostra.
struct CoverRoot: View {
    @EnvironmentObject private var library: Library
    @EnvironmentObject private var appLock: AppLock

    var body: some View {
        if library.vaultLocked {
            VaultUnlockView()
        } else if appLock.locked || (DemoSeeder.isActive && DemoSeeder.startScreen == "lock") {
            LockView(lock: appLock)
        } else {
            VStack(spacing: 14) {
                Image("AppLogo")
                    .resizable()
                    .interpolation(.high)
                    .frame(width: 84, height: 84)
                    .clipShape(RoundedRectangle(cornerRadius: 19, style: .continuous))
                    .accessibilityLabel("Prumo PDF")
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Theme.background.ignoresSafeArea())
        }
    }
}
