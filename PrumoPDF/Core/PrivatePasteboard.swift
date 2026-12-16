import UIKit
import UniformTypeIdentifiers

/// Texto copiado de documentos (1.18.1): fica só neste aparelho. Sem `.localOnly`, a Área de Transferência
/// Universal (Handoff) leva o texto para o Mac e o iPad da mesma conta Apple. Colar neste iPhone funciona como antes.
enum PrivatePasteboard {
    private static var ownChange = -1
    private static var writing = false
    private static var observer: NSObjectProtocol?

    static func copy(_ text: String) {
        // A notificação de mudança chega durante o setItems, na mesma linha de execução: sem esta trava, o guarda
        // regravaria o texto dentro da própria gravação, sem fim.
        writing = true
        defer {
            ownChange = UIPasteboard.general.changeCount
            writing = false
        }
        UIPasteboard.general.setItems([[UTType.plainText.identifier: text]], options: [.localOnly: true])
    }

    /// O "Copiar" do menu do sistema (no PDF e no modo leitor) grava direto na área de transferência geral. Com o
    /// app ativo, um texto copiado aqui dentro é regravado só para este aparelho, logo depois da cópia do sistema.
    static func startGuard() {
        guard observer == nil else { return }
        observer = NotificationCenter.default.addObserver(forName: UIPasteboard.changedNotification,
                                                          object: nil, queue: nil) { _ in
            guard !writing else { return }
            let count = UIPasteboard.general.changeCount
            DispatchQueue.main.async { regrab(expected: count) }
        }
    }

    private static func regrab(expected: Int) {
        let pb = UIPasteboard.general
        guard !writing, pb.changeCount == expected, expected != ownChange,
              UIApplication.shared.applicationState == .active,
              pb.numberOfItems == 1, pb.hasStrings, !pb.hasImages, !pb.hasURLs, let text = pb.string, !text.isEmpty
        else { return }
        copy(text)
    }
}
