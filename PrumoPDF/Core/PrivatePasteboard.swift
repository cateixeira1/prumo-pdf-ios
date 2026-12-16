import UIKit
import UniformTypeIdentifiers

/// Texto copiado de documentos (1.18.1): fica só neste aparelho. Sem `.localOnly`, a Área de Transferência
/// Universal (Handoff) leva o texto para o Mac e o iPad da mesma conta Apple. Colar neste iPhone funciona como antes.
enum PrivatePasteboard {
    private static var ownChange = -1
    private static var observer: NSObjectProtocol?

    static func copy(_ text: String) {
        UIPasteboard.general.setItems([[UTType.plainText.identifier: text]], options: [.localOnly: true])
        ownChange = UIPasteboard.general.changeCount
    }

    /// O "Copiar" do menu do sistema (no PDF e no modo leitor) grava direto na área de transferência geral. Com o
    /// app ativo, um texto copiado aqui dentro é regravado só para este aparelho.
    static func startGuard() {
        guard observer == nil else { return }
        observer = NotificationCenter.default.addObserver(forName: UIPasteboard.changedNotification,
                                                          object: nil, queue: .main) { _ in
            regrab()
        }
    }

    private static func regrab() {
        let pb = UIPasteboard.general
        guard pb.changeCount != ownChange, UIApplication.shared.applicationState == .active,
              pb.numberOfItems == 1, pb.hasStrings, !pb.hasImages, !pb.hasURLs, let text = pb.string, !text.isEmpty
        else { return }
        copy(text)
    }
}
