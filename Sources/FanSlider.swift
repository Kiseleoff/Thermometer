import SwiftUI
import AppKit

// Дискретное колёсико даёт один шаг за событие. На трекпаде накапливаем
// небольшие смещения только в пределах одного жеста и не учитываем инерцию.
struct FanScroll {
    private var remainder: CGFloat = 0
    private var lastTime: TimeInterval = -.infinity

    mutating func steps(for event: NSEvent) -> Int {
        guard event.type == .scrollWheel, abs(event.scrollingDeltaY) >= abs(event.scrollingDeltaX) else { return 0 }
        return steps(delta: event.scrollingDeltaY, precise: event.hasPreciseScrollingDeltas,
                     inverted: event.isDirectionInvertedFromDevice, phase: event.phase,
                     momentum: event.momentumPhase, time: event.timestamp)
    }

    mutating func steps(delta: CGFloat, precise: Bool, inverted: Bool, phase: NSEvent.Phase,
                        momentum: NSEvent.Phase, time: TimeInterval) -> Int {
        guard momentum.isEmpty, !phase.contains(.cancelled), !phase.contains(.ended) else {
            remainder = 0
            return 0
        }
        guard delta.isFinite, delta != 0 else { return 0 }
        let amount = inverted ? -delta : delta
        guard precise else {
            remainder = 0
            return amount > 0 ? 2 : -2
        }
        if phase.contains(.began) || time - lastTime > 0.35 || amount * remainder < 0 { remainder = 0 }
        lastTime = time
        remainder += min(40, max(-40, amount))
        let count = Int(remainder / 5)
        remainder -= CGFloat(count) * 5
        return count
    }
}

// У ползунка и значка свои накопители, чтобы жесты не влияли друг на друга.
final class FanSliderControl: NSSlider {
    private var wheel = FanScroll()
    var changed: ((Int) -> Void)?

    @objc func applyPosition() {
        guard isEnabled else { return }
        let value = Int(doubleValue.rounded())
        doubleValue = Double(value)
        changed?(value)
    }

    override func scrollWheel(with event: NSEvent) {
        guard isEnabled else { return }
        adjust(by: wheel.steps(for: event))
    }

    func adjust(by steps: Int) {
        guard isEnabled, steps != 0 else { return }
        let position = min(maxValue, max(minValue, doubleValue.rounded() + Double(steps)))
        guard position != doubleValue else { return }
        doubleValue = position
        applyPosition()
    }
}

struct FanSlider: NSViewRepresentable {
    let percent: Int
    let tint: Color
    let setPercent: (Int) -> Void

    func makeNSView(context: Context) -> FanSliderControl {
        let slider = FanSliderControl(frame: .zero)
        slider.minValue = Double(Config.manualRange.lowerBound)
        slider.maxValue = Double(Config.manualRange.upperBound)
        slider.isVertical = false
        slider.isContinuous = true
        slider.target = slider
        slider.action = #selector(FanSliderControl.applyPosition)
        slider.setAccessibilityLabel("Скорость обоих вентиляторов")
        let help = "Прокрутите колёсико или перетащите ползунок для ручной регулировки. " +
            "Шкала идёт от минимальных до максимальных оборотов каждого вентилятора."
        slider.toolTip = help
        slider.setAccessibilityHelp(help)
        return slider
    }

    func updateNSView(_ slider: FanSliderControl, context: Context) {
        slider.changed = setPercent
        slider.isEnabled = context.environment.isEnabled
        slider.trackFillColor = NSColor(tint)
        if slider.doubleValue != Double(percent) { slider.doubleValue = Double(percent) }
        slider.setAccessibilityValueDescription(percent == 0 ? "Минимум" : "\(percent) %")
    }
}
