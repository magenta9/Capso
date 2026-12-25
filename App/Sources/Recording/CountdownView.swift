import SwiftUI

/// One countdown face for a draggable self-timer and a click-through recording HUD.
struct CountdownView: View {
    static let size = CGSize(width: 112, height: 116)
    static let ringDiameter: CGFloat = 74
    static let cancelBadgeDiameter: CGFloat = 24
    static let cancelBadgeInset: CGFloat = 4

    let value: Int
    var duration: TimeInterval = 3
    var startDate: Date = .now
    var isRecording = true
    var showCancel = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var ringStrokeColor: Color {
        isRecording ? CapsoPalette.recordStatusCoral : CapsoPalette.darkAccent
    }

    var body: some View {
        ZStack(alignment: .topTrailing) {
            VStack(spacing: 6) {
                ZStack {
                    Circle().stroke(.white.opacity(0.16), lineWidth: 3)
                    TimelineView(.animation(minimumInterval: 1 / 30, paused: reduceMotion)) { context in
                        let remaining = reduceMotion ? Double(value) : duration - context.date.timeIntervalSince(startDate)
                        Circle()
                            .trim(from: 0, to: min(1, max(0, remaining / max(1, duration))))
                            .stroke(ringStrokeColor, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                            .rotationEffect(.degrees(-90))
                    }
                    Text(verbatim: "\(value)")
                        .font(.system(size: 40, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                        .contentTransition(reduceMotion ? .identity : .numericText(countsDown: true))
                        .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: value)
                }
                .frame(width: Self.ringDiameter, height: Self.ringDiameter)
                .padding(.top, 6)

                Text(showCancel ? String(localized: "Click to cancel") : String(localized: "Esc to cancel"))
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.white.opacity(0.85))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            .padding(.horizontal, 6)
            .frame(width: Self.size.width, height: Self.size.height)

            if showCancel {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: Self.cancelBadgeDiameter, height: Self.cancelBadgeDiameter)
                    .background(CapsoPalette.darkHUDControlFill, in: Circle())
                    .overlay(Circle().strokeBorder(CapsoPalette.darkHUDRim, lineWidth: 0.5))
                    .shadow(color: .black.opacity(0.30), radius: 2, y: 1)
                    .padding(.top, Self.cancelBadgeInset)
                    .padding(.trailing, Self.cancelBadgeInset)
                    .allowsHitTesting(false)
                    .transition(reduceMotion ? .identity : .opacity.combined(with: .scale(scale: 0.9)))
            }
        }
        .foregroundStyle(.white)
        .frame(width: Self.size.width, height: Self.size.height)
        .captureSurface(radius: 18)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: showCancel)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(isRecording ? String(localized: "Recording countdown") : String(localized: "Self-timer countdown"))
        .accessibilityValue(Text("\(value) seconds remaining"))
    }
}
