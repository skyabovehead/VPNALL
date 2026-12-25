import AppKit
import GuardCore
import SwiftUI

/// Окно со статусом, журналом и диагностикой: в панели длинному тексту тесно.
public struct DetailView: View {
    @ObservedObject private var model: GuardModel
    public init(model: GuardModel) { self.model = model }

    public var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let banner = model.ui.banner { BannerView(text: banner) }
            HStack(alignment: .firstTextBaseline) {
                Picker("Раздел", selection: $model.tab) {
                    ForEach(DetailTab.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                Spacer()
                if model.detailLoading { ProgressView().controlSize(.small) }
                Button { Task { await model.loadDetails() } } label: { Label("Обновить", systemImage: "arrow.clockwise") }
                    .disabled(model.detailLoading)
                    .keyboardShortcut("r")
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(model.detailText, forType: .string)
                } label: { Label("Скопировать всё", systemImage: "doc.on.doc") }
                    .disabled(model.detailText.isEmpty)
            }
            Text(model.tab.explanation).font(.callout).foregroundStyle(.secondary)
            if let error = model.detailError { ErrorView(error: error) }
            report
        }
        .padding(16)
        .frame(minWidth: 600, minHeight: 380)
        .onChange(of: model.tab, initial: true) { Task { await model.loadDetails() } }
    }

    private var content: AttributedString {
        let text = model.detailText
        if text.isEmpty { return AttributedString(model.detailLoading ? "Загружаю…" : "Пока пусто") }
        return model.tab == .journal ? ReportText.timeline(text) : ReportText.styled(text)
    }

    private var report: some View {
        ScrollViewReader { scroll in
            ScrollView {
                Text(content)
                    .font(.system(size: 12, design: .monospaced))
                    .lineSpacing(3)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
                Color.clear.frame(height: 0).id("end")
            }
            // Новое в журнале внизу, поэтому он сразу открывается на конце.
            .onChange(of: model.detailText, initial: true) { if model.tab == .journal { scroll.scrollTo("end", anchor: .bottom) } }
        }
        .background(.background.secondary, in: .rect(cornerRadius: 10))
        .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(.separator) }
    }
}

extension DetailTab {
    var explanation: String {
        switch self {
        case .status: "Что служба сообщает прямо сейчас."
        case .journal: "Что делали служба и сторож. Свежие записи внизу."
        case .diagnostics: "Проверка установки: права, ключи, правила. Ничего не меняет."
        }
    }
}
