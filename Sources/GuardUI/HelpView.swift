import GuardCore
import SwiftUI

/// Вкладка «Помощь»: вопросы списком, открыт один.
struct HelpView: View {
    @ObservedObject var model: GuardModel

    var body: some View {
        ScrollViewReader { scroll in
            ScrollView {
                VStack(spacing: 0) {
                    ForEach(HelpTopic.allCases, id: \.self) { topic in
                        if topic != HelpTopic.allCases.first { Divider().padding(.leading, 40) }
                        card(topic, isOpen: model.helpTopic == topic).id(topic)
                    }
                }
                .settingsCard()
            }
            .onChange(of: model.helpTopic, initial: true) {
                if let topic = model.helpTopic { scroll.scrollTo(topic, anchor: .top) }
            }
        }
    }

    private func card(_ topic: HelpTopic, isOpen: Bool) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Button { model.helpTopic = isOpen ? nil : topic } label: {
                HStack(spacing: 10) {
                    Image(systemName: isOpen ? "chevron.down" : "chevron.right")
                        .font(.callout.weight(.semibold)).foregroundStyle(.secondary)
                        .frame(width: 16).accessibilityHidden(true)
                    Text(topic.title).fontWeight(isOpen ? .semibold : .medium)
                        .multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, Card.inset).padding(.vertical, 12)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityValue(isOpen ? tr("открыто", "expanded") : tr("закрыто", "collapsed"))
            if isOpen {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(topic.lines, id: \.self) { line($0) }
                }
                .lineSpacing(2)
                .padding(.leading, 40).padding(.trailing, Card.inset).padding(.bottom, 16)
            }
        }
    }

    @ViewBuilder private func line(_ line: HelpTopic.Line) -> some View {
        switch line {
        case .step(let text): Text(text).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
        case .command(let text): CommandView(command: text)
        case .warning(let text):
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(StatusInk.orange).accessibilityHidden(true)
                Text(text).fontWeight(.medium).fixedSize(horizontal: false, vertical: true)
            }
        case .page: Link(tr("Страница проекта", "Project page"), destination: HelpTopic.page)
        }
    }
}
