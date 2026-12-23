import SwiftUI

struct ChartSamplePoint: Identifiable {
    let id = UUID()
    let timestamp: Date
    let value: Double
}

struct EnvTrendChartView: View {
    let title: String
    let unit: String
    let accent: Color
    let decimals: Int
    let points: [ChartSamplePoint]

    @State private var selectedIndex: Int?

    private static let timeFmt: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Circle()
                    .fill(accent)
                    .frame(width: 8, height: 8)
                Text(title)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(AppTheme.textPrimary)
                Spacer()
                if let idx = selectedIndex, idx >= 0, idx < points.count {
                    let pt = points[idx]
                    Text("\(Self.timeFmt.string(from: pt.timestamp)) · \(formatVal(pt.value)) \(unit)")
                        .font(.system(size: 12, weight: .bold, design: .monospaced))
                        .foregroundColor(accent)
                } else if let last = points.last {
                    Text("最新 \(formatVal(last.value)) \(unit)")
                        .font(.system(size: 12, weight: .medium, design: .monospaced))
                        .foregroundColor(AppTheme.textSecondary)
                } else {
                    Text("等待采样数据…")
                        .font(.system(size: 11))
                        .foregroundColor(AppTheme.textMuted)
                }
            }

            if points.count < 2 {
                ZStack {
                    RoundedRectangle(cornerRadius: 10)
                        .fill(AppTheme.bgInset)
                    Text(points.isEmpty ? "暂无数据点" : "采集到更多数据后自动绘制趋势曲线")
                        .font(.system(size: 11))
                        .foregroundColor(AppTheme.textMuted)
                }
                .frame(height: 126)
            } else {
                let stats = computeRange(points)
                ZStack(alignment: .topLeading) {
                    GeometryReader { geo in
                        let w = geo.size.width
                        let h = geo.size.height
                        let padTop: CGFloat = 14
                        let padBottom: CGFloat = 18
                        let padLeft: CGFloat = 48
                        let padRight: CGFloat = 10
                        let plotW = max(1, w - padLeft - padRight)
                        let plotH = max(1, h - padTop - padBottom)

                        Canvas { ctx, _ in
                            // Horizontal gridlines
                            let gridLines = 3
                            for i in 0...gridLines {
                                let y = padTop + plotH * CGFloat(i) / CGFloat(gridLines)
                                var p = Path()
                                p.move(to: CGPoint(x: padLeft, y: y))
                                p.addLine(to: CGPoint(x: w - padRight, y: y))
                                ctx.stroke(
                                    p,
                                    with: .color(AppTheme.strokeSubtle.opacity(0.6)),
                                    style: StrokeStyle(lineWidth: 0.7, dash: [4, 4])
                                )
                            }

                            let coords: [CGPoint] = points.enumerated().map { idx, pt in
                                let xRatio = CGFloat(idx) / CGFloat(max(1, points.count - 1))
                                let yRatio = CGFloat((pt.value - stats.minV) / stats.span)
                                let x = padLeft + xRatio * plotW
                                let y = padTop + (1.0 - yRatio) * plotH
                                return CGPoint(x: x, y: y)
                            }

                            // Area gradient
                            var fillPath = Path()
                            if let first = coords.first, let last = coords.last {
                                fillPath.move(to: CGPoint(x: first.x, y: padTop + plotH))
                                for pt in coords { fillPath.addLine(to: pt) }
                                fillPath.addLine(to: CGPoint(x: last.x, y: padTop + plotH))
                                fillPath.closeSubpath()
                                ctx.fill(
                                    fillPath,
                                    with: .linearGradient(
                                        Gradient(colors: [accent.opacity(0.32), accent.opacity(0.02)]),
                                        startPoint: CGPoint(x: 0, y: padTop),
                                        endPoint: CGPoint(x: 0, y: padTop + plotH)
                                    )
                                )
                            }

                            // Line path
                            var linePath = Path()
                            if let first = coords.first {
                                linePath.move(to: first)
                                for pt in coords.dropFirst() { linePath.addLine(to: pt) }
                                ctx.stroke(
                                    linePath,
                                    with: .color(accent),
                                    style: StrokeStyle(lineWidth: 2.0, lineCap: .round, lineJoin: .round)
                                )
                            }

                            // Active touch scrub indicator
                            if let sel = selectedIndex, sel >= 0, sel < coords.count {
                                let c = coords[sel]
                                var vLine = Path()
                                vLine.move(to: CGPoint(x: c.x, y: padTop))
                                vLine.addLine(to: CGPoint(x: c.x, y: padTop + plotH))
                                ctx.stroke(vLine, with: .color(AppTheme.textPrimary.opacity(0.5)), lineWidth: 1)

                                let glowRect = CGRect(x: c.x - 6, y: c.y - 6, width: 12, height: 12)
                                ctx.fill(Path(ellipseIn: glowRect), with: .color(accent.opacity(0.35)))
                                let dotRect = CGRect(x: c.x - 3.5, y: c.y - 3.5, width: 7, height: 7)
                                ctx.fill(Path(ellipseIn: dotRect), with: .color(accent))
                            }
                        }
                        .background(RoundedRectangle(cornerRadius: 10).fill(AppTheme.bgInset))
                        .overlay(
                            VStack {
                                HStack {
                                    Text(formatVal(stats.maxV))
                                        .font(.system(size: 9, design: .monospaced))
                                        .foregroundColor(AppTheme.textMuted)
                                    Spacer()
                                }
                                Spacer()
                                HStack {
                                    Text(formatVal((stats.maxV + stats.minV) / 2.0))
                                        .font(.system(size: 9, design: .monospaced))
                                        .foregroundColor(AppTheme.textMuted)
                                    Spacer()
                                }
                                Spacer()
                                HStack {
                                    Text(formatVal(stats.minV))
                                        .font(.system(size: 9, design: .monospaced))
                                        .foregroundColor(AppTheme.textMuted)
                                    Spacer()
                                }
                            }
                            .padding(.leading, 6)
                            .padding(.vertical, 10)
                            .allowsHitTesting(false)
                        )
                        .contentShape(Rectangle())
                        .gesture(
                            DragGesture(minimumDistance: 0)
                                .onChanged { val in
                                    let relX = (val.location.x - padLeft) / plotW
                                    let clamped = min(1.0, max(0.0, relX))
                                    let idx = Int((clamped * CGFloat(points.count - 1)).rounded())
                                    selectedIndex = idx
                                }
                                .onEnded { _ in
                                    selectedIndex = nil
                                }
                        )
                    }
                    .frame(height: 138)
                }

                HStack {
                    Text("最低 \(formatVal(stats.rawMin))")
                    Spacer()
                    Text("最高 \(formatVal(stats.rawMax)) \(unit)")
                }
                .font(.system(size: 10, design: .monospaced))
                .foregroundColor(AppTheme.textMuted)
            }
        }
        .tacticalCard(radius: 14)
    }

    private func computeRange(_ pts: [ChartSamplePoint]) -> (rawMin: Double, rawMax: Double, minV: Double, maxV: Double, span: Double) {
        let vals = pts.map(\.value)
        let rawMin = vals.min() ?? 0
        let rawMax = vals.max() ?? 1
        let pad = max(0.2, (rawMax - rawMin) * 0.14)
        let lo = rawMin - pad
        let hi = rawMax + pad
        return (rawMin, rawMax, lo, hi, max(0.001, hi - lo))
    }

    private func formatVal(_ v: Double) -> String {
        String(format: "%.\(decimals)f", v)
    }
}
