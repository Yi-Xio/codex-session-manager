import SwiftUI

struct OperationProgressView: View {
    let title: Text

    var body: some View {
        VStack(spacing: 12) {
            ProgressView()
                .progressViewStyle(OperationSpinnerStyle(diameter: 28))
                .accessibilityHidden(true)
            title.font(.headline)
        }
        .multilineTextAlignment(.center)
        .accessibilityElement(children: .combine)
    }
}

struct OperationSpinnerStyle: ProgressViewStyle {
    let diameter: CGFloat

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        let width = max(1.4, diameter / 11)
        TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: reduceMotion)) { timeline in
            let phase = timeline.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 0.9) / 0.9
            ZStack {
                Circle().strokeBorder(Color.accentColor.opacity(0.22), lineWidth: width)
                Circle()
                    .trim(from: 0, to: 0.72)
                    .stroke(Color.accentColor, style: StrokeStyle(lineWidth: width, lineCap: .round))
                    .padding(width / 2)
                    .rotationEffect(.degrees(reduceMotion ? -90 : phase * 360 - 90))
            }
        }
        .frame(width: diameter, height: diameter)
    }
}
