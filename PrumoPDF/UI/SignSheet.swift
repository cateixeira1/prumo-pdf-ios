import PDFKit
import SwiftUI
import UniformTypeIdentifiers

/// Assinar um PDF com o certificado A1 guardado no iPhone.
struct SignSheet: View {
    let item: PDFItem
    @EnvironmentObject private var library: Library
    @EnvironmentObject private var flow: AppFlow
    @Environment(\.dismiss) private var dismiss
    @State private var certs: [SigningCertificate] = []
    @State private var selected: String = ""
    @State private var stamp = UserDefaults.standard.object(forKey: "signStamp") as? Bool ?? true
    @State private var page = SignOptions.Page(rawValue: UserDefaults.standard.string(forKey: "signPage") ?? "") ?? .last
    @State private var position = SignOptions.Position(rawValue: UserDefaults.standard.string(forKey: "signPosition") ?? "") ?? .bottomLeft
    @State private var stampPage: StampPage?
    @State private var pageImage: UIImage?
    @State private var spot = CGPoint.zero
    @State private var pageNumber = 1
    @State private var remember = false
    @State private var askOverlap = false
    @State private var reason = ""
    @State private var level = ProtectionLevel.saved
    @State private var why = ProtectionLevel.Why.standard
    @State private var lockedLevel: ProtectionLevel?
    @State private var askLevelOne = false
    @State private var working = false
    @StateObject private var importer = CertificateImporter()

    private var already: Int { item.meta.signed ?? 0 }
    private var cert: SigningCertificate? { certs.first { $0.id == selected } }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Text(warning)
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(Theme.orange)
                }
                Section("Certificado") {
                    if certs.isEmpty {
                        Text("Nenhum certificado A1 neste iPhone.").foregroundStyle(Theme.secondaryText)
                    } else {
                        Picker("Certificado", selection: $selected) {
                            ForEach(certs) { c in
                                Text(c.name + (c.expired ? L(" (vencido)") : "")).tag(c.id)
                            }
                        }
                        if let c = cert {
                            Text(LF("Emitido por {}. Válido até {}.", c.issuer, c.certificate.notAfter.dayText))
                                .font(.system(size: 13))
                                .foregroundStyle(c.expired ? Theme.red : Theme.secondaryText)
                        }
                    }
                    Button("Adicionar certificado A1 (.pfx ou .p12)…") { importer.start() }
                }
                levelSection
                Section("Carimbo na página") {
                    Toggle("Mostrar a assinatura na página", isOn: $stamp)
                    if stamp, let sp = stampPage {
                        Stepper(value: $pageNumber, in: 1...max(1, sp.count)) {
                            Text(LF("Página {} de {}", pageNumber, sp.count))
                        }
                        StampPlacementView(page: sp, image: pageImage, spot: $spot, lines: previewLines)
                            .frame(height: 380)
                            .listRowInsets(EdgeInsets(top: 8, leading: 8, bottom: 8, trailing: 8))
                        Text("Arraste o carimbo até o lugar em que ele deve ficar. Depois de assinado, ele não pode mais ser movido.")
                            .font(.system(size: 13))
                            .foregroundStyle(Theme.secondaryText)
                        if PDFSigner.overlaps(sp, spot) {
                            Text("O carimbo está em cima de outra assinatura. Arraste para um lugar livre.")
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(Theme.red)
                        }
                        Toggle("Usar esta posição como padrão neste documento", isOn: $remember)
                        Text("As próximas assinaturas deste documento começam nesta página e nesta posição (dá para mudar a página e arrastar de novo). Se já houver um carimbo no lugar, o próximo fica logo acima ou abaixo dele.")
                            .font(.system(size: 13))
                            .foregroundStyle(Theme.secondaryText)
                    }
                }
                .onChange(of: pageNumber) { _, n in loadPage(n - 1, keep: spot) }
                Section("Motivo (opcional)") {
                    TextField("Ex.: Sou o autor deste documento", text: $reason)
                }
                Section {
                    PrimaryButton(title: working ? L("Assinando…") : L("Assinar"), color: Theme.blue,
                                  enabled: cert != nil && !working) { sign() }
                } footer: {
                    Text("Formato PAdES, reconhecido pelo Adobe Reader e por outros leitores de PDF. O Face ID (ou o código) confirma que é você. Com certificado ICP-Brasil, a assinatura tem a mesma validade jurídica da assinatura de próprio punho (MP 2.200-2/2001).")
                }
            }
            .navigationTitle("Assinar digitalmente")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancelar") { dismiss() } } }
            .modifier(CertificateImportModifier(importer: importer) { reload(select: $0) })
            .alert("Carimbo em cima de outra assinatura", isPresented: $askOverlap) {
                Button("Voltar", role: .cancel) {}
                Button("Assinar assim mesmo", role: .destructive) { checkLevel() }
            } message: {
                Text("O carimbo vai ficar em cima do carimbo de outra assinatura, e os dois vão ficar difíceis de ler. Depois de assinado, ele não pode mais ser movido.")
            }
            .alert("Nível 1 em PDF com vários campos de assinatura?", isPresented: $askLevelOne) {
                Button("Voltar", role: .cancel) {}
                Button("Assinar no nível 1", role: .destructive) { start() }
            } message: {
                Text(LF("Este PDF tem {} campos de assinatura. No nível 1, depois da sua assinatura ninguém mais poderá assinar os outros campos sem invalidar a sua. Para os outros poderem assinar, use o nível 2.", fieldCount))
            }
        }
        .interactiveDismissDisabled(working)
        .onAppear { reload(select: nil); loadLevel(); loadFirstPage() }
    }

    /// Linhas do carimbo com o certificado escolhido e a hora de agora (a hora de verdade é a da assinatura).
    private var previewLines: (size: CGFloat, lead: CGFloat, lines: [String]) {
        let c = cert?.certificate
        return PDFSigner.stampLayout(name: cert?.name ?? "", dateText: PDFSigner.stampDateText(Date()),
                                     serial: c?.serialHex ?? "", icp: c?.isICPBrasil ?? false)
    }

    /// Primeira vez: a página e a posição padrão deste documento, se houver; senão, a página dos Ajustes
    /// (primeira ou última) e o canto padrão, afastado dos carimbos que já estão na página.
    private func loadFirstPage() {
        let saved = item.meta.documentStampSpot
        remember = saved != nil
        guard let data = try? Data(contentsOf: item.url),
              let count = PDFDocument(data: data)?.pageCount, count > 0 else { return }
        let index = saved?.page ?? (page == .first ? 0 : count - 1)
        loadPage(index, keep: saved?.spot, data: data)
    }

    private func loadPage(_ index: Int, keep: CGPoint?, data: Data? = nil) {
        guard let data = data ?? (try? Data(contentsOf: item.url)),
              let sp = PDFSigner.stampPage(data, index: index) else { stampPage = nil; return }
        spot = PDFSigner.suggestSpot(sp, spot: keep, position: position)
        stampPage = sp
        if pageNumber != sp.index + 1 { pageNumber = sp.index + 1 }
        let target = CGSize(width: 700, height: 700 * max(sp.size.height, 1) / max(sp.size.width, 1))
        pageImage = PDFDocument(data: data)?.page(at: sp.index)?.thumbnail(of: target, for: .cropBox)
    }

    private var fieldCount: Int {
        if case .fields(let n) = why { return n }
        return 0
    }

    @ViewBuilder private var levelSection: some View {
        Section {
            if why == .signed {
                Text(lockedLevel.map { LF("O nível de proteção foi definido pela primeira assinatura ({}) e não muda mais.",
                                         $0.title.components(separatedBy: CharacterSet(charactersIn: ":："))[0]) }
                     ?? L("O nível de proteção foi definido pela primeira assinatura e não muda mais."))
                    .font(.system(size: 13))
                    .foregroundStyle(Theme.secondaryText)
            } else {
                Picker("Nível", selection: $level) {
                    ForEach(ProtectionLevel.allCases) { Text($0.title).tag($0) }
                }
                if fieldCount > 1 {
                    Text(LF("Este PDF tem {} campos de assinatura: o Prumo escolheu o nível 2, para os outros signatários ainda poderem assinar. Você pode mudar para o nível 1 ou 3.", fieldCount))
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(Theme.orange)
                }
                Text(level.explanation)
                    .font(.system(size: 13))
                    .foregroundStyle(Theme.secondaryText)
            }
        } header: {
            Text("Proteção do documento")
        }
    }

    private func loadLevel() {
        guard let data = try? Data(contentsOf: item.url) else { return }
        let r = ProtectionLevel.offered(for: data, preferred: ProtectionLevel.saved)
        why = r.why
        lockedLevel = r.level
        if why != .signed, let l = r.level { level = l }
    }

    private var warning: String {
        if already > 0 {
            let n = already == 1 ? L("1 assinatura") : LF("{} assinaturas", already)
            return LF("Este PDF já tem {}. A nova assinatura entra no próprio arquivo, sem mudar o conteúdo: as anteriores continuam válidas. O PDF continua sem poder ser alterado.", n)
        }
        return LF("Depois de assinado, o PDF não pode mais ser alterado: qualquer mudança (destaque, corte, numeração, páginas) invalida a assinatura. Por isso o Prumo assina uma cópia, “{}”, e o original continua como está.", LF(PDFSigner.nameTemplate, item.name))
    }

    private func reload(select id: String?) {
        certs = CertificateStore.all()
        if let id, certs.contains(where: { $0.id == id }) {
            selected = id
        } else if cert == nil {
            selected = certs.first(where: { !$0.expired })?.id ?? certs.first?.id ?? ""
        }
    }

    private func sign() {
        if stamp, let sp = stampPage, PDFSigner.overlaps(sp, spot) {
            askOverlap = true
        } else {
            checkLevel()
        }
    }

    private func checkLevel() {
        if why != .signed, fieldCount > 1, level == .noChanges {
            askLevelOne = true
        } else {
            start()
        }
    }

    private func start() {
        guard let c = cert else { return }
        UserDefaults.standard.set(stamp, forKey: "signStamp")
        if stamp, let sp = stampPage, sp.count > 1, sp.index == 0 || sp.index == sp.count - 1 {
            UserDefaults.standard.set(sp.index == 0 ? SignOptions.Page.first.rawValue : SignOptions.Page.last.rawValue,
                                      forKey: "signPage")
        }
        let placed = stamp ? stampPage : nil
        let options = SignOptions(stamp: stamp, page: page, position: position,
                                  pageIndex: placed?.index, spot: placed == nil ? nil : spot,
                                  remember: placed != nil && remember,
                                  reason: reason.trimmingCharacters(in: .whitespaces),
                                  level: why == .signed ? .standard : level)
        working = true
        Task {
            defer { working = false }
            var confirmed = true
            if !DemoSeeder.isActive { confirmed = await SignConfirmation.confirm() }
            guard confirmed else { return }
            do {
                let result = try await library.sign(item, with: c, options: options)
                dismiss()
                flow.toast(LF("PDF assinado: {}", result.name), actionTitle: L("Abrir")) { flow.open(.document(result.id)) }
            } catch {
                flow.show(error: error)
            }
        }
    }
}

/// A página pequena, com o carimbo do tamanho real (na mesma escala) por cima. O carimbo é arrastado com o dedo;
/// tocar num lugar da página leva o carimbo para lá. Os carimbos que já estão na página aparecem em cinza.
struct StampPlacementView: View {
    let page: StampPage
    let image: UIImage?
    @Binding var spot: CGPoint
    let lines: (size: CGFloat, lead: CGFloat, lines: [String])
    @State private var dragStart: CGPoint?

    var body: some View {
        GeometryReader { geo in
            let scale = min(geo.size.width / max(page.size.width, 1), geo.size.height / max(page.size.height, 1))
            let w = page.size.width * scale, h = page.size.height * scale
            let origin = CGPoint(x: (geo.size.width - w) / 2, y: (geo.size.height - h) / 2)
            let stampW = PDFSigner.stampSize.width * scale, stampH = PDFSigner.stampSize.height * scale
            ZStack(alignment: .topLeading) {
                Group {
                    if let image {
                        Image(uiImage: image).resizable().interpolation(.medium)
                    } else {
                        Color.white
                    }
                }
                .frame(width: w, height: h)
                .overlay(Rectangle().stroke(Color.black.opacity(0.25), lineWidth: 1))
                .offset(x: origin.x, y: origin.y)
                .onTapGesture(coordinateSpace: .named("placer")) { p in
                    move(to: CGPoint(x: (p.x - origin.x - stampW / 2) / w, y: (p.y - origin.y - stampH / 2) / h))
                }
                ForEach(Array(page.others.enumerated()), id: \.offset) { _, r in
                    Rectangle()
                        .fill(Color.gray.opacity(0.28))
                        .overlay(Rectangle().stroke(Color.gray, style: StrokeStyle(lineWidth: 1, dash: [3, 2])))
                        .frame(width: r.width * scale, height: r.height * scale)
                        .offset(x: origin.x + r.minX * scale, y: origin.y + r.minY * scale)
                        .allowsHitTesting(false)
                }
                stampBox(scale: scale)
                    .frame(width: stampW, height: stampH)
                    .offset(x: origin.x + spot.x * w, y: origin.y + spot.y * h)
                    .gesture(DragGesture(minimumDistance: 0)
                        .onChanged { v in
                            let start = dragStart ?? spot
                            if dragStart == nil { dragStart = spot }
                            move(to: CGPoint(x: start.x + v.translation.width / w, y: start.y + v.translation.height / h))
                        }
                        .onEnded { _ in dragStart = nil })
                    .accessibilityElement()
                    .accessibilityLabel(Text("Carimbo da assinatura"))
                    .accessibilityHint(Text("Arraste o carimbo até o lugar em que ele deve ficar. Depois de assinado, ele não pode mais ser movido."))
                    .accessibilityAdjustableAction { direction in
                        switch direction {
                        case .increment: move(to: CGPoint(x: spot.x, y: spot.y + 0.05))
                        case .decrement: move(to: CGPoint(x: spot.x, y: spot.y - 0.05))
                        @unknown default: break
                        }
                    }
            }
            .coordinateSpace(.named("placer"))
        }
    }

    private func move(to p: CGPoint) {
        spot = PDFSigner.clamp(page, p)
    }

    private func stampBox(scale: CGFloat) -> some View {
        let pad = PDFSigner.stampPadX * scale
        return ZStack(alignment: .leading) {
            Rectangle().fill(Color.white.opacity(0.92))
            Rectangle().stroke(Theme.blue, lineWidth: 1.5)
            if lines.size * scale >= 3 {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(lines.lines.enumerated()), id: \.offset) { _, line in
                        Text(verbatim: line)
                            .font(.custom("Helvetica", fixedSize: lines.size * scale))
                            .foregroundStyle(Color.black)
                            .lineLimit(1)
                            .frame(height: lines.lead * scale, alignment: .leading)
                    }
                }
                .padding(.leading, pad)
            }
        }
        .contentShape(Rectangle())
    }
}

/// Escolher o arquivo do certificado e digitar a senha.
@MainActor
final class CertificateImporter: ObservableObject {
    @Published var picking = false
    @Published var askPassword = false
    @Published var password = ""
    var data: Data?

    func start() { picking = true }
}

struct CertificateImportModifier: ViewModifier {
    @ObservedObject var importer: CertificateImporter
    let onImported: (String) -> Void
    @EnvironmentObject private var flow: AppFlow

    func body(content: Content) -> some View {
        content
            .fileImporter(isPresented: $importer.picking, allowedContentTypes: [.pkcs12, .data]) { result in
                guard case .success(let url) = result else { return }
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                do {
                    importer.data = try Data(contentsOf: url)
                    importer.password = ""
                    importer.askPassword = true
                } catch {
                    flow.show(error: error)
                }
            }
            .alert("Senha do certificado", isPresented: $importer.askPassword) {
                SecureField("Senha", text: $importer.password)
                Button("Cancelar", role: .cancel) { importer.data = nil }
                Button("Adicionar") { add() }
            } message: {
                Text("A senha só serve para abrir o arquivo agora: o certificado vai para as Chaves do iPhone, só neste aparelho, e a senha não fica gravada. A chave fica protegida pelo próprio iOS: cada assinatura exige o Face ID ou o código do iPhone.")
            }
    }

    private func add() {
        guard let data = importer.data else { return }
        importer.data = nil
        do {
            let c = try CertificateStore.importP12(data, password: importer.password)
            importer.password = ""
            flow.toast(LF("Certificado adicionado: {}", c.name) + (c.expired ? L(" (vencido)") : ""))
            onImported(c.id)
        } catch {
            importer.password = ""
            flow.show(error: error)
        }
    }
}

/// Seção "Assinatura digital" dos Ajustes: certificados guardados, adicionar e remover.
struct CertificatesCard: View {
    @State private var certs: [SigningCertificate] = []
    @StateObject private var importer = CertificateImporter()
    @State private var removing: SigningCertificate?

    var body: some View {
        TileCard {
            VStack(alignment: .leading, spacing: 10) {
                if certs.isEmpty {
                    Label("Nenhum certificado A1 neste iPhone", systemImage: "signature")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(Theme.text)
                } else {
                    ForEach(certs) { c in
                        HStack(alignment: .top) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(c.name).font(.system(size: 15, weight: .semibold)).foregroundStyle(Theme.text)
                                Text(LF("Emitido por {} · válido até {}", c.issuer, c.certificate.notAfter.dayText) + (c.expired ? " · " + L("VENCIDO") : ""))
                                    .font(.system(size: 12.5))
                                    .foregroundStyle(c.expired ? Theme.red : Theme.secondaryText)
                                Text(c.systemProtected
                                     ? L("Chave protegida pelo iOS: o Face ID ou o código é exigido a cada assinatura.")
                                     : L("Sem a proteção do iOS: o iPhone não tinha código quando o certificado foi adicionado. Defina um código no iPhone, remova o certificado e adicione de novo."))
                                    .font(.system(size: 12.5))
                                    .foregroundStyle(c.systemProtected ? Theme.secondaryText : Theme.orange)
                            }
                            Spacer()
                            Button(role: .destructive) { removing = c } label: { Image(systemName: "trash") }
                                .accessibilityLabel(LF("Remover o certificado de {}", c.name))
                        }
                    }
                }
                Button("Adicionar certificado A1 (.pfx ou .p12)…") { importer.start() }
                    .buttonStyle(.bordered)
                    .font(.system(size: 15, weight: .semibold))
                Text("O certificado fica nas Chaves do iPhone, só neste aparelho (não vai para o iCloud nem para backups). A senha do arquivo não é gravada; cada assinatura pede o Face ID ou o código, exigido pelo próprio iOS para usar a chave. Se o código do iPhone for removido, o iOS apaga a chave: adicione o certificado de novo. Certificado A3 (token ou cartão) não funciona no iPhone: use o Prumo para Windows, que liga o token pelo Windows.")
                    .font(.system(size: 13))
                    .foregroundStyle(Theme.secondaryText)
            }
        }
        .modifier(CertificateImportModifier(importer: importer) { _ in certs = CertificateStore.all() })
        .confirmationDialog("Remover o certificado?", isPresented: Binding(get: { removing != nil },
                                                                          set: { if !$0 { removing = nil } }),
                            titleVisibility: .visible, presenting: removing) { c in
            Button("Remover", role: .destructive) {
                CertificateStore.remove(c)
                certs = CertificateStore.all()
            }
            Button("Cancelar", role: .cancel) {}
        } message: { c in
            Text(LF("O certificado de {} sai deste iPhone. O arquivo .pfx que você tem continua onde estava, e os PDFs já assinados continuam válidos.", c.name))
        }
        .onAppear { certs = CertificateStore.all() }
    }
}

/// Ajustes: nível de proteção padrão da assinatura (DocMDP) e o que cada nível significa.
struct SignLevelCard: View {
    @AppStorage("signLevel") private var raw = ProtectionLevel.standard.rawValue

    private var level: ProtectionLevel { ProtectionLevel(rawValue: raw) ?? .standard }

    var body: some View {
        TileCard {
            VStack(alignment: .leading, spacing: 10) {
                Text("Nível padrão ao assinar")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(Theme.text)
                Picker("Nível padrão", selection: $raw) {
                    ForEach(ProtectionLevel.allCases) { Text($0.title).tag($0.rawValue) }
                }
                .pickerStyle(.menu)
                Text(level.explanation)
                    .font(.system(size: 13))
                    .foregroundStyle(Theme.secondaryText)
                Text("O nível vale para a primeira assinatura do PDF (assinatura de certificação, DocMDP) e depois não muda. Na hora de assinar, dá para trocar o nível daquele PDF. PDF com mais de um campo de assinatura usa o nível 2 automaticamente, e o Prumo confirma com você antes de assinar. Nenhum nível impede que outro programa grave uma alteração no arquivo: o que muda é que a assinatura deixa de valer (ou é marcada como alterada), e leitores como o Adobe Acrobat avisam. Por isso o Prumo assina uma cópia (“Nome - assinado”), mantém o original editável e desliga as ferramentas de edição na cópia.")
                    .font(.system(size: 13))
                    .foregroundStyle(Theme.secondaryText)
            }
        }
    }
}
