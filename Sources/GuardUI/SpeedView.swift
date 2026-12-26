import GuardCore
import SwiftUI

/// «↓ 12,4  ↑ 0,8 Мбит/с». Ширина чисел постоянная, иначе строка дрожала бы каждую секунду.
struct RateText: View {
    let rate: SpeedRate?

    var body: some View {
        Text("↓ \(rate.map { SpeedRate.text($0.down) } ?? "…")   ↑ \(rate.map { SpeedRate.text($0.up) } ?? "…") \(SpeedRate.unit)")
            .monospacedDigit()
            .accessibilityLabel(rate.map { Self.spoken($0.down, $0.up) } ?? tr("считаю", "measuring"))
    }

    static func spoken(_ down: Double, _ up: Double) -> String {
        tr("загрузка \(SpeedRate.text(down)), отправка \(SpeedRate.text(up)) мегабит в секунду", "download \(SpeedRate.text(down)), upload \(SpeedRate.text(up)) megabits per second")
    }
}

/// Строка на панели: сколько идёт сейчас.
struct SpeedCard: View {
    @ObservedObject var speed: SpeedModel
    let hasProxy: Bool
    let open: () -> Void

    var body: some View {
        Button(action: open) {
            HStack(spacing: 12) {
                SettingsIcon(name: "speedometer")
                Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 1) {
                    row("VPN", speed.vpn)
                    if hasProxy { row(tr("Прокси", "Proxy"), speed.proxied) }
                }
                .font(.callout)
                Spacer(minLength: 0)
                Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.secondary).accessibilityHidden(true)
            }
            .settingsRow()
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .help(tr("Скорость сейчас. Открыть замер", "Speed right now. Open the speed test"))
        .accessibilityElement(children: .ignore)
        .accessibilityAddTraits(.isButton)
        .accessibilityLabel(tr("Скорость сейчас. Открыть замер", "Speed right now. Open the speed test"))
        .accessibilityValue(spoken)
    }

    private func row(_ name: String, _ rate: SpeedRate?) -> some View {
        GridRow {
            Text(name).fontWeight(.medium)
            Text("↓ \(rate.map { SpeedRate.text($0.down) } ?? "…")").frame(minWidth: 46, alignment: .leading)
            Text("↑ \(rate.map { SpeedRate.text($0.up) } ?? "…") \(SpeedRate.unit)")
        }
        .monospacedDigit().lineLimit(1)
    }

    private var spoken: String {
        [("VPN", speed.vpn), (tr("Прокси", "Proxy"), hasProxy ? speed.proxied : nil)]
            .compactMap { name, rate in rate.map { "\(name): \(RateText.spoken($0.down, $0.up))" } }.joined(separator: ". ")
    }
}

/// Вкладка «Скорость».
struct SpeedView: View {
    @ObservedObject var speed: SpeedModel
    @ObservedObject var model: GuardModel
    @ObservedObject var proxy: ProxyModel

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Text(tr("Сейчас", "Now")).settingsHeading()
                VStack(spacing: 0) {
                    now("globe", "VPN", tr("Весь интернет этого Mac", "All internet on this Mac"), speed.isThroughVPN ? .some(speed.vpn) : nil, tr("не работает", "not connected"))
                    Divider().padding(.leading, Card.textInset)
                    now("arrow.triangle.branch", tr("Прокси", "Proxy"), tr("Часть, которая идёт через прокси", "The part that goes through the proxy"),
                        speed.hasProxy && speed.isThroughVPN ? .some(speed.proxied) : nil, tr("выключен", "off"))
                }
                .settingsCard()
                HStack {
                    Text(tr("Замер", "Speed test")).settingsHeading()
                    Spacer()
                    if speed.progress == nil {
                        Button { Task { await speed.start() } } label: { Label(tr("Измерить", "Start"), systemImage: "play.fill") }
                            .buttonStyle(.borderedProminent).disabled(!speed.canStart)
                    } else {
                        Button(tr("Остановить", "Stop"), action: speed.stop)
                    }
                }
                .padding(.top, 6)
                if let problem = speed.problem { ProxyNotice(text: problem) }
                if !speed.isThroughVPN, speed.progress == nil {
                    Text(tr("Замер доступен, когда интернет идёт через VPN.", "The test is available while the internet goes through the VPN.")).font(.callout).foregroundStyle(.secondary)
                }
                if speed.progress != nil || !speed.results.isEmpty {
                    VStack(spacing: 0) {
                        if let progress = speed.progress { running(progress) }
                        ForEach(speed.results) { result in
                            if speed.progress != nil || result.id != speed.results.first?.id { Divider().padding(.leading, Card.textInset) }
                            row(result)
                        }
                    }
                    .settingsCard()
                }
                Text(note).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var note: String {
        tr("Замер идёт на сервер Apple и потратит примерно до 300 МБ трафика", "The test uses an Apple server and up to about 300 MB of data")
            + (proxy.isConnected ? tr(" и ещё до 60 МБ через прокси", ", plus up to 60 MB through the proxy") : "")
            + tr(". Чтобы сравнить страны, смени страну и измерь ещё раз.", ". To compare countries, change the country and run it again.")
            + (proxy.isConnected ? tr(" Прокси работает поверх VPN, поэтому обычно он медленнее.", " The proxy runs over the VPN, so it is usually slower.")
                : tr(" Включи прокси, и замер проверит его отдельно.", " Turn the proxy on to test it separately."))
    }

    /// `rate`: nil, если этот путь не работает; .some(nil), если ещё считаем.
    private func now(_ symbol: String, _ title: String, _ text: String, _ rate: SpeedRate??, _ off: String) -> some View {
        HStack(spacing: 12) {
            SettingsIcon(name: symbol)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.body.weight(.medium))
                Text(text).font(.callout).foregroundStyle(.secondary)
            }
            Spacer(minLength: 12)
            if let rate { RateText(rate: rate) } else { Text(off).foregroundStyle(.secondary) }
        }
        .settingsRow()
        .accessibilityElement(children: .combine)
    }

    private func running(_ progress: SpeedModel.Progress) -> some View {
        let name = progress.route == .vpn ? "VPN" : tr("Прокси", "Proxy")
        let (text, value): (String, Double?) = switch progress.step {
        case .delay: (tr("проверяю задержку", "checking the delay"), nil)
        case .down(let value): (tr("загрузка", "download"), value)
        case .up(let value): (tr("отправка", "upload"), value)
        }
        return HStack(spacing: 12) {
            ProgressView().controlSize(.small).frame(width: Card.iconWidth)
            Text("\(name): \(text)").font(.body.weight(.medium))
            Spacer(minLength: 12)
            if let value { Text("\(SpeedRate.text(value)) \(SpeedRate.unit)").font(.title3.weight(.semibold)).monospacedDigit() }
        }
        .settingsRow()
        .accessibilityElement(children: .combine)
    }

    private func row(_ result: SpeedResult) -> some View {
        let numbers = result.numbers, time = result.date.formatted(Date.FormatStyle(locale: Locale(identifier: tr("ru_RU", "en_GB"))).hour().minute())
        return HStack(spacing: 12) {
            if result.route == .vpn, let server = result.server {
                Text(server.flag).font(.system(size: 22)).frame(width: Card.iconWidth).accessibilityHidden(true)
            } else { SettingsIcon(name: result.route == .vpn ? "globe" : "arrow.triangle.branch") }
            VStack(alignment: .leading, spacing: 2) {
                Text(result.address.map { tr("Прокси \($0)", "Proxy \($0)") } ?? result.server.map { "VPN, \($0.place)" } ?? "VPN")
                    .font(.body.weight(.medium)).lineLimit(1).truncationMode(.middle)
                Text([result.server?.code, time].compactMap(\.self).joined(separator: ", ")).font(.callout).foregroundStyle(.secondary)
            }
            Spacer(minLength: 12)
            VStack(alignment: .trailing, spacing: 2) {
                RateText(rate: SpeedRate(down: numbers.down, up: numbers.up)).font(.body.weight(.medium))
                Text(tr("задержка \(Int(numbers.delay.rounded())) мс", "delay \(Int(numbers.delay.rounded())) ms")).font(.callout).foregroundStyle(.secondary)
            }
            .fixedSize()
        }
        .settingsRow()
        .accessibilityElement(children: .combine)
    }
}
