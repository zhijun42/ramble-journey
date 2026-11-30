import ActivityKit
import SwiftUI

struct RecordingActivity: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        var levels: [Double]
    }

    var startedAt: Date
}

struct LevelBars: View {
    let levels: [Double]
    var color: Color = .orange
    var spacing: CGFloat = 3

    var body: some View {
        GeometryReader { geometry in
            let count = max(1, levels.count)
            let width = max(1, (geometry.size.width - spacing * CGFloat(count - 1)) / CGFloat(count))
            HStack(spacing: spacing) {
                ForEach(levels.indices, id: \.self) { index in
                    Capsule()
                        .fill(color.opacity(index == levels.indices.last ? 1 : 0.75))
                        .frame(width: width, height: max(2, geometry.size.height * levels[index]))
                }
            }
            .frame(maxHeight: .infinity)
        }
        .accessibilityHidden(true)
    }
}
