import SwiftUI

private let aquaLine = Color(red: 0.39, green: 0.94, blue: 0.83)
private let russian = Locale(identifier: "ru_RU")

private func degreesLabel(_ value: Double) -> String {
    String(format: "%.1f", locale: russian, value) + "°"
}
private func dateLabel(_ date: Date, _ span: TimeInterval, detail: Bool = false) -> String {
    let style = Date.FormatStyle(locale: russian)
    if detail {
        return date.formatted(style.day().month(.abbreviated).hour().minute().second())
    }
    if span < 180 { return date.formatted(style.hour().minute().second()) }
    if span <= 86400 { return date.formatted(style.hour().minute()) }
    if span < 4 * 86400 { return date.formatted(style.day().month(.abbreviated).hour().minute()) }
    return date.formatted(style.day().month(.abbreviated))
}

private struct Plot: View {
    let data: HistorySummary
    let threshold: Int
    @State private var hovered: Double?
    @State private var locked: Date?
    private var selected: HistoryPoint? {
        guard let x = locked.map({ $0.timeIntervalSince(data.start) / data.span }) ?? hovered else { return nil }
        return data.closest(x)
    }

    var body: some View {
        let minimum = floor((min(data.low, Double(threshold)) - 3) / 5) * 5
        let maximum = ceil((max(data.high, Double(threshold)) + 3) / 5) * 5
        let step = max(5, ceil((maximum - minimum) / 20) * 5)
        let top = minimum + 4 * step
        let pick = selected
        VStack(spacing: 0) {
            GeometryReader { geo in
                let w = max(1, geo.size.width - 47), h = max(1, geo.size.height - 42)
                let left: CGFloat = 38
                let chartTop: CGFloat = 12
                let y: (Double) -> CGFloat = { chartTop + h * (top - $0) / (top - minimum) }
                let x: (HistoryPoint) -> CGFloat = { left + w * data.x($0) }
                ZStack(alignment: .topLeading) {
                    Canvas { context, size in
                        func stroke(_ line: Path, _ color: Color, _ width: CGFloat, dash: [CGFloat] = []) {
                            context.stroke(line, with: .color(color), style: StrokeStyle(lineWidth: width,
                                lineCap: .round, lineJoin: .round, dash: dash))
                        }
                        func line(_ p: CGPoint, _ q: CGPoint, _ color: Color, dash: [CGFloat] = []) {
                            var path = Path()
                            path.move(to: p); path.addLine(to: q)
                            stroke(path, color, 0.8, dash: dash)
                        }
                        for i in 0...4 {
                            let t = minimum + Double(i) * step
                            let label = Text("\(Int(t))°").font(.system(size: 11)).foregroundColor(.white.opacity(0.65))
                            context.draw(label, at: CGPoint(x: left-9, y: y(t)), anchor: .trailing)
                            line(CGPoint(x: left, y: y(t)), CGPoint(x: left+w, y: y(t)), .white.opacity(0.16))
                        }
                        for i in 0...4 {
                            let xPos = left + w * CGFloat(i)/4
                            let instant = data.start.addingTimeInterval(data.span * Double(i)/4)
                            let label = Text(dateLabel(instant, data.span)).font(.system(size: 11)).foregroundColor(.white.opacity(0.7))
                            context.draw(label, at: CGPoint(x: xPos, y: chartTop+h+17),
                                         anchor: i == 0 ? .leading : i == 4 ? .trailing : .center)
                        }
                        let target = y(Double(threshold))
                        line(CGPoint(x: left, y: target), CGPoint(x: left+w, y: target), .orange, dash: [5,4])

                        func series(_ group: ArraySlice<HistoryPoint>) {
                            guard let first = group.first else { return }
                            var band = Path(), mean = Path()
                            band.move(to: CGPoint(x: x(first), y: y(first.high)))
                            mean.move(to: CGPoint(x: x(first), y: y(first.sum / Double(first.count))))
                            for p in group.dropFirst() {
                                band.addLine(to: CGPoint(x: x(p), y: y(p.high)))
                                mean.addLine(to: CGPoint(x: x(p), y: y(p.sum / Double(p.count))))
                            }
                            for p in group.reversed() { band.addLine(to: CGPoint(x: x(p), y: y(p.low))) }
                            band.closeSubpath()
                            context.fill(band, with: .color(aquaLine.opacity(0.2)))
                            stroke(band, aquaLine.opacity(0.15), 0.8)
                            stroke(mean, aquaLine, 1.8)
                            if group.count == 1 {
                                let middle = y(first.sum / Double(first.count))
                                line(CGPoint(x: x(first), y: y(first.high)), CGPoint(x: x(first), y: y(first.low)), aquaLine)
                                context.fill(Path(ellipseIn: CGRect(x: x(first)-2, y: middle-2, width: 4, height: 4)), with: .color(aquaLine))
                            }
                        }
                        var start = 0
                        for i in data.points.indices.dropFirst() {
                            let a = data.points[i-1], b = data.points[i]
                            if a.session != b.session || b.start.timeIntervalSince(a.end) > 75 {
                                series(data.points[start..<i])
                                start = i
                            }
                        }
                        series(data.points[start...])
                        if let p = pick ?? data.points.last {
                            let px = x(p), py = y(p.sum / Double(p.count))
                            if pick != nil {
                                line(CGPoint(x: px, y: chartTop), CGPoint(x: px, y: chartTop+h), .white.opacity(0.55), dash: [3,3])
                            }
                            context.fill(Path(ellipseIn: CGRect(x: px-7, y: py-7, width: 14, height: 14)), with: .color(aquaLine.opacity(0.22)))
                            context.fill(Path(ellipseIn: CGRect(x: px-3.5, y: py-3.5, width: 7, height: 7)), with: .color(aquaLine))
                        }
                    }
                    if let p = pick {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(dateLabel(p.start, data.span, detail: true)).foregroundStyle(.white.opacity(0.8))
                            Text(degreesLabel(p.sum / Double(p.count)) + "C").font(.system(size: 19, weight: .semibold, design: .rounded))
                            if p.count > 1 { Text("\(degreesLabel(p.low)) - \(degreesLabel(p.high))").foregroundStyle(aquaLine) }
                        }.monospacedDigit().font(.system(size: 12))
                        .padding(11).background(.black.opacity(0.8), in: RoundedRectangle(cornerRadius: 10))
                        .offset(x: x(p) > left + w / 2 ? x(p) - 168 : x(p) + 10, y: 12)
                        .allowsHitTesting(false)
                    }
                }
                .contentShape(Rectangle())
                .onContinuousHover { phase in
                    switch phase {
                    case .active(let p): hovered = (p.x - left) / w
                    case .ended: hovered = nil
                    }
                }
                .onTapGesture { location in
                    let pos = (location.x - left) / w
                    if locked == nil, let p = data.closest(pos) {
                        locked = p.start.addingTimeInterval(p.end.timeIntervalSince(p.start) / 2)
                    } else { locked = nil }
                }
            }
        }
        .onChange(of: data.period) { _,_ in locked = nil; hovered = nil }
        .accessibilityLabel("График температуры")
    }
}

struct HistoryPanel: View {
    @ObservedObject var archive: HistoryArchive
    @ObservedObject var model: Model

    private func measurements(_ count: Int) -> String {
        if (11...14).contains(count % 100) { return "замеров" }
        switch count % 10 { case 1: return "замер"; case 2...4: return "замера"; default: return "замеров" }
    }

    private func metric(_ label: String, _ number: String, _ color: Color) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label).font(.system(size: 12, weight: .medium)).foregroundStyle(.white.opacity(0.75))
            Text(number).font(.system(size: 29, weight: .medium, design: .rounded))
                .monospacedDigit().foregroundStyle(color).lineLimit(1).minimumScaleFactor(0.7)
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    var body: some View {
        let data = archive.result
        let available = data.count > 0
        VStack(alignment: .leading, spacing: 14) {
            Choice(options: HistoryPeriod.allCases, selected: archive.selected, title: { $0.rawValue },
                   choose: archive.choose)
            HStack {
                if let start = data.first, let end = data.last {
                    Text("\(dateLabel(start, data.span, detail: true)) - \(dateLabel(end, data.span, detail: true))")
                        .monospacedDigit().lineLimit(1)
                } else { Text("Пока нет измерений") }
                Spacer()
                if archive.selected != .run && data.isPartial {
                    Toggle("Только период с данными", isOn: Binding(get: { archive.fit }, set: archive.fitData))
                        .toggleStyle(.checkbox)
                }
            }.font(.system(size: 12)).foregroundStyle(.secondary).frame(height: 18)
            VStack(alignment: .leading, spacing: 17) {
                HStack(spacing: 12) {
                    metric("Сейчас", model.degrees.map { "\($0)°" } ?? "--", Color(nsColor: model.band.ink(dark: true)))
                    metric("Минимум", available ? degreesLabel(data.low) : "--", .white)
                    metric("Средняя", available ? degreesLabel(data.mean) : "--", aquaLine)
                    metric("Максимум", available ? degreesLabel(data.high) : "--", .white)
                }
                if available {
                    Plot(data: data, threshold: model.config.threshold)
                        .id(archive.fit).frame(minHeight: 208)
                } else {
                    Text(archive.failed ? "История недоступна" : "Жду первое измерение…")
                        .foregroundStyle(.white.opacity(0.8)).frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                HStack(spacing: 18) {
                    HStack(spacing: 6) { Capsule().fill(aquaLine).frame(width: 17, height: 2); Text("Температура") }
                    HStack(spacing: 6) { RoundedRectangle(cornerRadius: 2).fill(aquaLine.opacity(0.32)).frame(width: 17, height: 9); Text("Мин. и макс.") }
                    HStack(spacing: 6) { Text("- -").foregroundStyle(.orange); Text("Порог \(model.config.threshold) °C") }
                    Spacer()
                    if available { Text("\(data.count) \(measurements(data.count))").foregroundStyle(.white.opacity(0.65)) }
                }.font(.system(size: 12, weight: .medium))
            }.padding(21).foregroundStyle(.white)
            .background(LinearGradient(colors: [Color(red: 0.07, green: 0.17, blue: 0.27),
                    Color(red: 0.04, green: 0.29, blue: 0.34)], startPoint: .topLeading, endPoint: .bottomTrailing),
                        in: RoundedRectangle(cornerRadius: 19, style: .continuous))
            HStack(spacing: 6) {
                Image(systemName: archive.failed ? "exclamationmark.triangle" : "cursorarrow.motionlines")
                Text(archive.failed ? "Не удалось прочитать или сохранить историю на Mac." :
                    "Наведите на график, чтобы увидеть значение. Нажмите, чтобы закрепить его.")
                Spacer()
                if archive.failed { Button("Повторить") { archive.refresh() } }
            }.font(.system(size: 12)).foregroundStyle(.secondary)
        }.padding(.horizontal, 20).padding(.top, 5).padding(.bottom, 18)
        .frame(minWidth: 650, minHeight: 475)
    }
}
