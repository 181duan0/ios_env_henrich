import SwiftUI
import Combine

struct DashboardView: View {
    @EnvironmentObject var store: SensorStore
    @EnvironmentObject var ble: HenrichBleManager

    @State private var nowTick = Date()
    private let refreshTimer = Timer.publish(every: 2.0, on: .main, in: .common).autoconnect()

    var body: some View {
        NavigationStack {
            ZStack {
                AppTheme.bgCanvas.ignoresSafeArea()

                VStack(spacing: 0) {
                    headerBar

                    if store.devices.isEmpty {
                        emptyStateView
                    } else {
                        ScrollView {
                            LazyVStack(spacing: 12) {
                                ForEach(store.devices) { dev in
                                    NavigationLink(destination: SensorDetailView(deviceId: dev.id)) {
                                        SensorCardView(
                                            device: dev,
                                            tempUnit: store.tempUnit,
                                            pressUnit: store.pressureUnit,
                                            now: nowTick
                                        )
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                            .padding(.horizontal, 14)
                            .padding(.top, 10)
                            .padding(.bottom, 24)
                        }
                    }
                }
            }
            .navigationBarHidden(true)
            .onAppear {
                if ble.bluetoothState == .poweredOn && ble.connectionState == .disconnected {
                    ble.startScanning()
                }
            }
            .onReceive(refreshTimer) { tick in
                nowTick = tick
            }
        }
    }

    private var headerBar: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center) {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 8) {
                        Circle()
                            .fill(ble.isScanning ? AppTheme.accentTeal : AppTheme.textMuted)
                            .frame(width: 9, height: 9)
                        Text("Henrich 环境传感器")
                            .font(.system(size: 20, weight: .bold))
                            .foregroundColor(AppTheme.textPrimary)
                    }
                    Text("\(ble.bluetoothStatusLabel) · 已发现 \(store.devices.count) 台")
                        .font(.system(size: 12))
                        .foregroundColor(AppTheme.textSecondary)
                }

                Spacer()

                Button {
                    if ble.isScanning {
                        ble.stopScanning()
                    } else {
                        ble.startScanning()
                    }
                } label: {
                    Text(ble.isScanning ? "暂停" : "扫描")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(AppTheme.accentTeal)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(Capsule().fill(AppTheme.accentTealDim))
                }
            }

            HStack(spacing: 8) {
                Button { store.toggleTempUnit() } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "thermometer.medium")
                            .font(.system(size: 11))
                        Text("温度: \(store.tempUnit.label)")
                            .font(.system(size: 12, weight: .semibold))
                    }
                    .foregroundColor(AppTheme.accentTemp)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(Capsule().fill(AppTheme.accentTempDim))
                }

                Button { store.cyclePressureUnit() } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "gauge.medium")
                            .font(.system(size: 11))
                        Text("气压: \(store.pressureUnit.label)")
                            .font(.system(size: 12, weight: .semibold))
                    }
                    .foregroundColor(AppTheme.accentPress)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(Capsule().fill(AppTheme.accentPressDim))
                }

                Spacer()

                Text("零连接实时广播")
                    .font(.system(size: 11))
                    .foregroundColor(AppTheme.textMuted)
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 10)
        .padding(.bottom, 12)
        .background(AppTheme.bgSurface)
        .overlay(
            Rectangle()
                .frame(height: 1)
                .foregroundColor(AppTheme.strokeSubtle),
            alignment: .bottom
        )
    }

    private var emptyStateView: some View {
        VStack(spacing: 16) {
            Spacer()
            ZStack {
                Circle()
                    .fill(AppTheme.accentTealDim.opacity(0.6))
                    .frame(width: 82, height: 82)
                Image(systemName: "dot.radiowaves.left.and.right")
                    .font(.system(size: 34))
                    .foregroundColor(AppTheme.accentTeal)
            }
            Text("正在搜寻附近的 Henrich 传感器…")
                .font(.system(size: 17, weight: .semibold))
                .foregroundColor(AppTheme.textPrimary)
            Text("无需配对连接，通电后的传感器（HR-ENV-XXXX）将通过低功耗蓝牙广播实时回传温度、湿度与气压数据。\n\n若设备处于 OTA 救砖引导态（长按按键 8 秒），也会自动出现在此列表供一键恢复。")
                .font(.system(size: 13))
                .foregroundColor(AppTheme.textSecondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)
            Spacer()
        }
    }
}

struct SensorCardView: View {
    let device: HenrichSensorDevice
    let tempUnit: TempUnit
    let pressUnit: PressureUnit
    let now: Date

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            // Card header
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(device.displayName)
                            .font(.system(size: 16, weight: .bold))
                            .foregroundColor(AppTheme.textPrimary)
                            .lineLimit(1)
                        if device.isOtaRescueMode {
                            StatusPill(text: "OTA 引导态", fg: AppTheme.statusOta, bg: AppTheme.statusOta.opacity(0.18))
                        }
                    }
                    Text("ID \(device.shortIdHex) · Series 0x\(String(format: "%04X", device.seriesId))")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundColor(AppTheme.textMuted)
                }

                Spacer()

                VStack(alignment: .trailing, spacing: 3) {
                    HStack(spacing: 6) {
                        if let mv = device.vbatMv {
                            let pct = device.vbatPct ?? 0
                            let battColor = device.isLowBatt ? AppTheme.statusErr : AppTheme.statusOk
                            Text(String(format: "%.2fV · %d%%", Double(mv) / 1000.0, pct))
                                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                .foregroundColor(battColor)
                        }
                        Text("\(device.rssi) dBm")
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundColor(AppTheme.textSecondary)
                    }
                    Text(ageText)
                        .font(.system(size: 10))
                        .foregroundColor(AppTheme.textMuted)
                }
            }

            // Status badges row
            if device.isHeaterActive || device.isLowBatt || device.isPairingWindow || device.isPrivateBound {
                HStack(spacing: 6) {
                    if device.isHeaterActive {
                        StatusPill(text: "加热除湿中", fg: AppTheme.statusWarn, bg: AppTheme.statusWarn.opacity(0.18))
                    }
                    if device.isLowBatt {
                        StatusPill(text: "电量偏低", fg: AppTheme.statusErr, bg: AppTheme.statusErr.opacity(0.18))
                    }
                    if device.isPairingWindow {
                        StatusPill(text: "配对窗口", fg: AppTheme.accentTeal, bg: AppTheme.accentTealDim)
                    }
                    if device.isPrivateBound {
                        StatusPill(text: "私有绑定", fg: AppTheme.accentRh, bg: AppTheme.accentRhDim)
                    }
                    Spacer()
                }
            }

            // 3 Ruuvi-style live environmental parameter tiles
            HStack(spacing: 8) {
                metricTile(
                    label: "温度",
                    value: EnvPhysics.formatTemp(device.tempC, unit: tempUnit),
                    unit: tempUnit.label,
                    accent: AppTheme.accentTemp,
                    bg: AppTheme.accentTempDim.opacity(0.65)
                )
                metricTile(
                    label: "相对湿度",
                    value: EnvPhysics.formatRh(device.rhPct),
                    unit: "%RH",
                    accent: AppTheme.accentRh,
                    bg: AppTheme.accentRhDim.opacity(0.65)
                )
                metricTile(
                    label: "本站气压",
                    value: EnvPhysics.formatPressure(device.pressHpa, unit: pressUnit),
                    unit: pressUnit.label,
                    accent: AppTheme.accentPress,
                    bg: AppTheme.accentPressDim.opacity(0.65)
                )
            }

            // Derived psychrometrics footer
            HStack {
                Text(derivedSummary)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundColor(AppTheme.textSecondary)
                    .lineLimit(1)
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(AppTheme.textMuted)
            }
        }
        .tacticalCard(border: device.isOtaRescueMode ? AppTheme.statusOta.opacity(0.7) : AppTheme.strokeSubtle)
    }

    private func metricTile(label: String, value: String, unit: String, accent: Color, bg: Color) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label)
                .font(.system(size: 10, weight: .medium))
                .foregroundColor(AppTheme.textSecondary)
            Text(value)
                .font(.system(size: 20, weight: .bold, design: .rounded))
                .foregroundColor(accent)
                .minimumScaleFactor(0.7)
                .lineLimit(1)
            Text(unit)
                .font(.system(size: 10, weight: .semibold))
                .foregroundColor(accent.opacity(0.85))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 10)
        .padding(.vertical, 9)
        .background(RoundedRectangle(cornerRadius: 11, style: .continuous).fill(bg))
    }

    private var derivedSummary: String {
        if let t = device.tempC, let rh = device.rhPct {
            let dp = EnvPhysics.formatTemp(EnvPhysics.dewPointC(tempC: t, rhPct: rh), unit: tempUnit)
            let wb = EnvPhysics.formatTemp(EnvPhysics.wetBulbC(tempC: t, rhPct: rh), unit: tempUnit)
            if let p = device.pressHpa {
                let da = Int(EnvPhysics.densityAltitudeMeters(tempC: t, rhPct: rh, pressHpa: p))
                let sign = da >= 0 ? "+" : ""
                return "露点 \(dp)\(tempUnit.label) · 湿球 \(wb)\(tempUnit.label) · 密高 \(sign)\(da)m"
            }
            return "露点 \(dp)\(tempUnit.label) · 湿球 \(wb)\(tempUnit.label)"
        }
        return device.isOtaRescueMode ? "点击进入 OTA 救砖恢复界面" : "点击查看实时曲线、配置与 OTA 升级"
    }

    private var ageText: String {
        let diff = Int(max(0, now.timeIntervalSince(device.lastSeen)))
        return diff <= 2 ? "刚刚更新" : "\(diff)s 前"
    }
}
