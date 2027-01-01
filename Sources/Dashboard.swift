import SwiftUI

private let mintGlow = Color(red: 0.39, green: 0.94, blue: 0.83)
private let teal = Color(red: 0.02, green: 0.46, blue: 0.46)

private struct HistoryChart: View {
    let points: [Sample]
    let threshold: Int?
    private var duration: String {
        guard let start = points.first, let end = points.last else { return "" }
        let seconds = Int(end.time.timeIntervalSince(start.time).rounded())
        if seconds < 15 { return "15 с" }
        if seconds >= 295 { return "5 мин" }
        if seconds < 60 { return "\(seconds) с" }
        return "\(seconds / 60) мин \(seconds % 60) с"
    }
    var body: some View {
        VStack(spacing: 8) {
            HStack {
                Text("Температура")
                Spacer()
                Text(duration).opacity(0.7)
                Image(systemName: "arrow.up.left.and.arrow.down.right").font(.system(size: 11)).opacity(0.78)
            }.font(.system(size: 12, weight: .medium))
            Canvas { context, size in
                let low = min(30, (points.map(\.value).min() ?? 30) - 5)
                let high = max(100, (points.map(\.value).max() ?? 100) + 4)
                func y(_ value: Double) -> CGFloat { (high - value) / (high - low) * size.height }
                func grid(_ level: CGFloat, _ color: Color, _ dashed: Bool) {
                    var path = Path()
                    path.move(to: CGPoint(x: 0, y: level))
                    path.addLine(to: CGPoint(x: size.width, y: level))
                    context.stroke(path, with: .color(color), style: StrokeStyle(lineWidth: 0.8, dash: dashed ? [4, 4] : []))
                }
                for n in 0...3 { grid(CGFloat(n) * size.height / 3, .white.opacity(0.16), false) }
                if let threshold { grid(y(Double(threshold)), .orange.opacity(0.9), true) }
                guard let last = points.last else { return }
                let span = max(15, min(300, last.time.timeIntervalSince(points.first!.time)))
                let vertices = points.map { point in
                    CGPoint(x: (1 - last.time.timeIntervalSince(point.time) / span) * (size.width - 4),
                            y: y(point.value))
                }
                var graph = Path()
                graph.move(to: vertices[0])
                for i in vertices.indices.dropFirst() {
                    let a = vertices[i-1], b = vertices[i]
                    graph.addCurve(to: b, control1: CGPoint(x: a.x + (b.x - a.x) * 0.4, y: a.y),
                                   control2: CGPoint(x: b.x - (b.x - a.x) * 0.4, y: b.y))
                }
                let end = vertices.last!
                var area = graph
                area.addLine(to: CGPoint(x: end.x, y: size.height))
                area.addLine(to: CGPoint(x: vertices[0].x, y: size.height))
                area.closeSubpath()
                context.fill(area, with: .linearGradient(Gradient(colors: [mintGlow.opacity(0.36), mintGlow.opacity(0.01)]),
                                                        startPoint: .zero, endPoint: CGPoint(x: 0, y: size.height)))
                context.stroke(graph, with: .color(mintGlow), style: StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
                context.fill(Path(ellipseIn: CGRect(x: end.x - 6, y: end.y - 6, width: 12, height: 12)), with: .color(mintGlow.opacity(0.2)))
                context.fill(Path(ellipseIn: CGRect(x: end.x - 3, y: end.y - 3, width: 6, height: 6)), with: .color(mintGlow))
            }
            HStack {
                let values = points.map(\.value)
                Text("Мин. " + (values.min().map { "\(Int($0))°" } ?? "-"))
                Spacer()
                Text("Макс. " + (values.max().map { "\(Int($0))°" } ?? "-"))
            }.font(.system(size: 11, weight: .medium)).monospacedDigit().opacity(0.8)
        }.accessibilityElement(children: .combine)
    }
}

private struct Tachometer: View {
    let index: Int
    let reading: FanReading?
    let single: Bool
    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "fanblades.fill").font(.system(size: 22)).foregroundStyle(mintGlow)
            VStack(alignment: .leading, spacing: 5) {
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    Text(single ? "Вентилятор" : "Вент. \(index + 1)").font(.system(size: 12, weight: .medium)).opacity(0.8)
                    Spacer(minLength: 4)
                    Text(reading?.rpm.map { String(Int($0.rounded())) } ?? "-")
                        .font(.system(size: 16, weight: .semibold)).monospacedDigit()
                    Text("об/мин").font(.system(size: 11)).opacity(0.8)
                }
                GeometryReader { geo in
                    let fraction = reading?.maximum.flatMap { $0 > 0 ? min(1, max(0, (reading?.rpm ?? 0) / $0)) : nil } ?? 0
                    Capsule().fill(.white.opacity(0.17)).overlay(alignment: .leading) {
                        Capsule().fill(mintGlow.opacity(0.82)).frame(width: geo.size.width * fraction)
                    }
                }.frame(height: 3)
            }
        }
        .help(reading?.maximum.map { "Максимум \(Int($0)) об/мин" } ?? "Обороты недоступны")
        .accessibilityElement(children: .combine)
    }
}

private struct Overview: View {
    @ObservedObject var model: Model
    @State private var hovering = false
    var body: some View {
        VStack(spacing: 14) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 5) {
                        Label(model.chip, systemImage: "cpu")
                            .font(.system(size: 13, weight: .medium)).foregroundStyle(.white.opacity(0.88))
                            .lineLimit(1).minimumScaleFactor(0.88)
                        Spacer(minLength: 0)

                    }
                    HStack(alignment: .firstTextBaseline, spacing: 3) {
                        Text(model.degrees.map(String.init) ?? "--")
                            .font(.system(size: 66, weight: .medium, design: .rounded)).monospacedDigit()
                            .contentTransition(.numericText())
                        Text("°C").font(.system(size: 29, weight: .medium, design: .rounded))
                    }
                    .foregroundStyle(Color(nsColor: model.band.ink(dark: true)))
                    .frame(height: 68)
                    HStack(spacing: 6) {
                        Circle().fill(model.highlight ? Color(nsColor: TemperatureScale.Band.red.ink(dark: true)) : mintGlow)
                            .frame(width: 7, height: 7)
                        Text(model.statusDescription).font(.system(size: 12, weight: .medium)).lineLimit(1).minimumScaleFactor(0.85)
                    }
                }
                .frame(width: 191, alignment: .leading)
                .help(model.temperatureHint + "\n" + model.scale.hint)
                Button { model.showHistory?() } label: {
                    HistoryChart(points: model.history, threshold: model.config.enabled ? model.config.threshold : nil)
                        .frame(height: 102).padding(7)
                        .background(.white.opacity(hovering ? 0.075 : 0), in: RoundedRectangle(cornerRadius: 10))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .onHover { hovering = $0 }
                .accessibilityLabel("Открыть историю температуры")
                .help("История температуры за текущий запуск, сутки, неделю или месяц")
            }
            Rectangle().fill(.white.opacity(0.16)).frame(height: 1)
            HStack(spacing: 22) {
                if let fans = model.reading?.fans, !fans.isEmpty {
                    if fans.count <= 2 {
                        ForEach(fans, id: \.index) { fan in
                            Tachometer(index: fan.index, reading: fan, single: fans.count == 1)
                        }
                    } else {
                        Label("Вентиляторов: \(fans.count)", systemImage: "fanblades.fill")
                        Spacer()
                        let speeds = fans.compactMap(\.rpm)
                        if let low = speeds.min(), let high = speeds.max() {
                            Text("\(Int(low)) - \(Int(high)) об/мин").monospacedDigit()
                        }
                    }
                } else {
                    Label(model.isFanless ? "Охлаждение" : model.coolingStatus, systemImage: model.isFanless ? "leaf.fill" : "info.circle")
                    Spacer()
                    if model.isFanless { Text("Пассивное").foregroundStyle(mintGlow) }
                }
            }.font(.system(size: 13, weight: .medium)).frame(height: 30)
        }
        .padding(.horizontal, 22).padding(.vertical, 19)
        .foregroundStyle(.white)
        .background {
            RoundedRectangle(cornerRadius: 19, style: .continuous)
                .fill(LinearGradient(colors: [Color(red: 0.07, green: 0.17, blue: 0.27),
                    Color(red: 0.04, green: 0.29, blue: 0.34)], startPoint: .topLeading, endPoint: .bottomTrailing))
                .overlay(RoundedRectangle(cornerRadius: 19, style: .continuous).strokeBorder(.white.opacity(0.09)))
        }
    }
}

struct Choice<Value: Hashable>: View {
    let options: [Value]
    let selected: Value
    let title: (Value) -> String
    var symbol: ((Value) -> String)? = nil
    let choose: (Value) -> Void
    @State private var hovered: Value?
    @Environment(\.colorScheme) var appearance
    var body: some View {
        HStack(spacing: 3) {
            ForEach(options, id: \.self) { value in
                let active = value == selected
                Button { choose(value) } label: {
                    HStack(spacing: 5) {
                        if let symbol { Image(systemName: symbol(value)).font(.system(size: 13, weight: .medium)) }
                        Text(title(value)).font(.system(size: 12.5, weight: active ? .semibold : .medium))
                            .lineLimit(1).minimumScaleFactor(0.9)
                    }
                    .foregroundStyle(active ? (appearance == .dark ? Color.black.opacity(0.86) : .white) : Color.primary)
                    .frame(maxWidth: .infinity).frame(height: 32)
                    .background(RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(active ? (appearance == .dark ? mintGlow : teal) : Color.primary.opacity(hovered == value ? 0.09 : 0)))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(active ? .isSelected : [])
                .onHover { inside in hovered = inside ? value : nil }
            }
        }.padding(3).background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 11))
    }
}

struct Dashboard: View {
    @ObservedObject var model: Model
    let processor: ProcessorMonitor
    let eset: ESETMonitor
    @Environment(\.colorScheme) var appearance
    private var accent: Color { appearance == .dark ? mintGlow : teal }
    private var fanInfo: String {
        if model.external { return "Вентиляторами управляет другая программа. Для смены режима закройте её." }
        if model.state.triggered && model.config.action != .slow { return "Достигнут порог температуры. Обороты увеличены до максимума." }
        if model.config.profile == .manual {
            if model.state.manualBoost { return "Из-за нагрева обороты временно выше заданных." }
            if let targets = model.manualTargets {
                if model.config.manualPercent == 100 { return "Заданы максимальные обороты - \(targets)." }
                return "Задано \(targets). При сильном нагреве обороты вырастут."
            }
        }
        return model.config.profile.info
    }
    private var speedControl: some View {
        let manual = model.config.profile == .manual
        let level = model.fanLevel
        return HStack(spacing: 8) {
            Text(manual ? "Вручную" : "Скорость")
                .font(.system(size: 12, weight: .medium)).fixedSize()
                .frame(width: 62, alignment: .trailing)
                .foregroundStyle(manual ? accent : Color.secondary)
            FanSlider(percent: level ?? 0, tint: accent, setPercent: model.setManualPercent)
                .frame(width: 174, height: 22)
                .disabled(model.authorizing || model.external || level == nil)
            Text(level.map { $0 == 0 ? "Мин." : "\($0) %" } ?? "-")
                .font(.system(size: 14, weight: .semibold, design: .rounded)).monospacedDigit()
                .foregroundStyle(manual ? accent : Color.primary)
                .fixedSize()
                .frame(width: 46, alignment: .trailing)
        }
    }
    private var coolingSummary: some View {
        let condition = ProcessInfo.processInfo.thermalState
        let label: String
        switch condition {
        case .nominal: label = "В норме"
        case .fair: label = "Умеренный нагрев"
        case .serious: label = "Сильный нагрев"
        case .critical: label = "Критический нагрев"
        @unknown default: label = "Нет данных"
        }
        let info: String
        if model.reading == nil { info = "Проверяю датчики и доступные режимы питания…" }
        else if model.peak == nil { info = "Температура недоступна. Состояние нагрева сообщает macOS. Нагрузку приложений можно проверить справа." }
        else if model.isFanless { info = "Этот Mac охлаждается без вентиляторов. Чтобы уменьшить нагрев, ограничьте нагрузку приложений справа." }
        else { info = "Ручная регулировка обдува на этом Mac недоступна. Можно следить за нагревом и ограничивать нагрузку приложений." }
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Состояние по данным macOS").font(.system(size: 16, weight: .semibold))
                Spacer()
                if model.authorizing { ProgressView().controlSize(.small) }
                Text(label).font(.system(size: 13, weight: .medium))
                    .foregroundStyle(condition == .nominal ? accent : Color.orange)
            }
            HStack(spacing: 5) {
                ForEach(0..<4, id: \.self) { index in
                    Capsule().fill(index > condition.rawValue ? Color.primary.opacity(0.09)
                        : [accent, Color.yellow, .orange, .red][index])
                }
            }.frame(height: 5).accessibilityHidden(true)
            Text(info).font(.system(size: 12)).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }.frame(minHeight: 91, alignment: .center)
    }

    private var actionInfo: String {
        if !model.controls.available {
            return "Порог меняет цвет индикатора. Автоматическое управление температурой недоступно."
        }
        let back = model.config.threshold - 5
        if model.config.enabled { return "Возврат к прежним настройкам через 20 секунд при \(back) °C или ниже." }
        switch model.config.action {
        case .cool: return "По достижении порога обороты вырастут до максимума."
        case .slow: return "При нагреве Mac временно перейдёт в режим энергосбережения."
        case .both: return "При нагреве включатся максимальный обдув и энергосбережение."
        }
    }

    var body: some View {
        HStack(alignment: .top, spacing: 19) {
            controls.frame(width: 516).fixedSize(horizontal: false, vertical: true)
            Divider()
            Color.clear.frame(width: 350).overlay { ProcessorPanel(monitor: processor, eset: eset) }
        }
        .padding(.horizontal, 19).padding(.top, 5).padding(.bottom, 20)
        .fixedSize()
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private var controls: some View {
        VStack(spacing: 0) {
            Overview(model: model)
            Group {
                if model.controls.fans {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Text(model.fanHeading).font(.system(size: 16, weight: .semibold))
                            Spacer()
                            if model.authorizing { ProgressView().controlSize(.small) }
                            speedControl
                        }.frame(height: 22)
                        Choice(options: Profile.allCases.filter { $0 != .manual }, selected: model.config.profile,
                               title: { $0.name }, symbol: { $0.symbol }, choose: model.setProfile)
                            .disabled(model.authorizing)
                        HStack(alignment: .top, spacing: 6) {
                            Image(systemName: model.external ? "exclamationmark.circle" : "info.circle")
                                .foregroundStyle(model.external ? .orange : .secondary)
                            Text(fanInfo).lineLimit(2).fixedSize(horizontal: false, vertical: true)
                        }.font(.system(size: 12)).foregroundStyle(.secondary)
                    }
                } else {
                    coolingSummary
                }
            }.padding(.top, 19).padding(.horizontal, 4)
            Divider().padding(.vertical, 17)
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text(model.controls.available ? "При нагреве" : "Цвет индикатора").font(.system(size: 16, weight: .semibold))
                    Spacer()
                    if model.controls.available {
                        Toggle("Реагировать на нагрев", isOn: Binding(get: { model.config.enabled }, set: model.enable))
                            .toggleStyle(.switch).labelsHidden().disabled(model.authorizing).tint(teal)
                    }
                }
                HStack(spacing: 14) {
                    Text("Порог").font(.system(size: 13, weight: .medium))
                    Slider(value: Binding(get: { Double(model.config.threshold) },
                                          set: { model.setThreshold(Int($0.rounded())) }),
                           in: Double(Config.limits.lowerBound)...Double(Config.limits.upperBound), step: 1)
                        .tint(accent).accessibilityLabel("Температура срабатывания")
                    HStack(spacing: 5) {
                        Text("\(model.config.threshold) °C").font(.system(size: 17, weight: .semibold, design: .rounded))
                            .monospacedDigit()
                        Stepper("Порог", value: Binding(get: { model.config.threshold }, set: model.setThreshold),
                                in: Config.limits).labelsHidden()
                    }
                }.frame(height: 27).disabled(model.authorizing)
                if model.controls.actions.count > 1 {
                    Choice(options: model.controls.actions, selected: model.config.action,
                           title: { $0.name }, choose: model.setAction)
                        .disabled(model.authorizing)
                } else if let action = model.controls.actions.first {
                    Label(action.name, systemImage: action == .slow ? "leaf" : "fanblades")
                        .foregroundStyle(accent).font(.system(size: 13, weight: .medium))
                        .frame(maxWidth: .infinity, minHeight: 38)
                        .background(accent.opacity(0.09), in: RoundedRectangle(cornerRadius: 10))
                } else {
                    Text(model.scale.hint).font(.system(size: 12)).foregroundStyle(.secondary)
                        .frame(minHeight: 38)
                }
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: model.config.enabled ? "arrow.uturn.backward.circle" : "info.circle")
                    Text(actionInfo).fixedSize(horizontal: false, vertical: true)
                }.font(.system(size: 12)).foregroundStyle(.secondary)
            }.padding(.horizontal, 4)
            if let message = model.warning {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    Text(message).font(.system(size: 12)).fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    Button { model.warning = nil } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.plain).accessibilityLabel("Закрыть уведомление")
                }.padding(10).background(Color.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: 10))
                    .padding(.top, 14)
            }
        }
    }
}
