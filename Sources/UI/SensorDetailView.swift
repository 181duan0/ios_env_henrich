import SwiftUI
import UniformTypeIdentifiers
import UIKit

struct SensorDetailView: View {
    let deviceId: UUID

    @EnvironmentObject var store: SensorStore
    @EnvironmentObject var ble: HenrichBleManager

    enum DetailTab: String, CaseIterable {
        case live = "实时与趋势"
        case control = "控制与校准"
        case ota = "OTA 升级"
    }

    enum TimeWindow: String, CaseIterable {
        case m10 = "10分"
        case h1 = "1小时"
        case h24 = "24小时"
        case h72 = "72小时"

        var seconds: TimeInterval {
            switch self {
            case .m10: return 600
            case .h1: return 3600
            case .h24: return 86400
            case .h72: return 259200
            }
        }
    }

    @State private var selectedTab: DetailTab = .live
    @State private var chartWindow: TimeWindow = .h1

    // Control inputs
    @State private var tempOffText = "0.00"
    @State private var rhOffText = "0.00"
    @State private var pressOffText = "0.00"
    @State private var bindTokenText = "0000"
    @State private var silentOn = false
    @State private var kestrelOn = true
    @State private var autoHeaterOn = true
    @State private var osrIdx = 1
    @State private var loadedConfigOnce = false

    // Dialogs & sharing
    @State private var showRenameAlert = false
    @State private var renameInput = ""
    @State private var showFactoryResetAlert = false
    @State private var toastMessage: String?
    @State private var csvShareURL: URL?
    @State private var showCsvShareSheet = false

    // OTA State (STRICTLY ZERO URLS)
    private let cloudProvider: FirmwareCloudProvider = DefaultFirmwareCloudProvider()
    @State private var isCheckingCloud = false
    @State private var cloudStatusText = "点击「检查云端新版本」连接官方 Henrich 专属通道查询最新主机固件。"
    @State private var latestCloudRelease: CloudFirmwareRelease?
    @State private var showCloudOtaConfirm = false

    @State private var showFileImporter = false
    @State private var localFwData: Data?
    @State private var localFwName: String?
    @State private var localFileStatusText = "支持手机文件管理中的 .hex / .bin 主机固件包，导入后自动执行 6 道安全闸门预检。"

    @State private var isOtaBusy = false
    @State private var otaPhase = "待命"
    @State private var otaProgress = 0
    @State private var otaLogs: [String] = ["[OTA] 已就绪，支持双区无缝无线升级与救砖恢复。"]
    @State private var otaAlertTitle: String?
    @State private var otaAlertMessage: String?

    private var device: HenrichSensorDevice? {
        store.device(for: deviceId)
    }

    private var isThisConnected: Bool {
        ble.connectedDeviceId == deviceId && ble.connectionState == .ready
    }

    var body: some View {
        ZStack {
            AppTheme.bgCanvas.ignoresSafeArea()

            VStack(spacing: 0) {
                connectionStatusBar

                Picker("", selection: $selectedTab) {
                    ForEach(DetailTab.allCases, id: \.self) { tab in
                        Text(tab.rawValue).tag(tab)
                    }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(AppTheme.bgSurface)

                ScrollView {
                    VStack(spacing: 12) {
                        switch selectedTab {
                        case .live:
                            liveTabContent
                        case .control:
                            controlTabContent
                        case .ota:
                            otaTabContent
                        }
                    }
                    .padding(14)
                    .padding(.bottom, 24)
                }
            }

            if let msg = toastMessage {
                VStack {
                    Spacer()
                    Text(msg)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundColor(AppTheme.textPrimary)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .background(Capsule().fill(AppTheme.bgCardElevated).shadow(radius: 8))
                        .overlay(Capsule().stroke(AppTheme.accentTeal.opacity(0.6), lineWidth: 1))
                        .padding(.bottom, 24)
                }
                .transition(.opacity)
                .allowsHitTesting(false)
            }
        }
        .navigationTitle(device?.displayName ?? "Henrich 传感器")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                Button {
                    renameInput = device?.customAlias ?? device?.displayName ?? ""
                    showRenameAlert = true
                } label: {
                    Image(systemName: "pencil")
                        .foregroundColor(AppTheme.accentTeal)
                }
            }
        }
        .onAppear {
            if device?.isOtaRescueMode == true {
                selectedTab = .ota
            }
            syncControlInputsFromDevice()
        }
        .onChange(of: device?.configSnapshot?.logCount) { _ in
            syncControlInputsFromDevice()
        }
        .onDisappear {
            if !isOtaBusy && ble.connectedDeviceId == deviceId {
                ble.disconnectActive()
                ble.startScanning()
            }
        }
        .alert("重命名传感器", isPresented: $showRenameAlert) {
            TextField("输入自定义名称", text: $renameInput)
            Button("保存") { store.setAlias(renameInput, for: deviceId) }
            Button("取消", role: .cancel) {}
        }
        .alert("确认恢复出厂设置？", isPresented: $showFactoryResetAlert) {
            Button("确认恢复", role: .destructive) {
                runConnectedAction("恢复出厂设置") {
                    await ble.sendConfigCommand(TangoProtocol.buildCmdFactoryReset())
                }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("将重置采样周期、三路校准偏移与私有绑定令牌为默认值。")
        }
        .alert("确认开始云端无线升级", isPresented: $showCloudOtaConfirm) {
            Button("开始升级") {
                if let rel = latestCloudRelease {
                    startCloudOtaFlow(release: rel)
                }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("即将下载官方固件 v\(latestCloudRelease?.version ?? "--") 并无线刷入传感器。升级全程受 6 道互斥闸门与设备端 TG58 硬门禁保护，请保持电池充足并靠近设备。")
        }
        .alert(otaAlertTitle ?? "OTA 提示", isPresented: Binding(
            get: { otaAlertMessage != nil },
            set: { if !$0 { otaAlertMessage = nil } }
        )) {
            Button("知道了", role: .cancel) {}
        } message: {
            Text(otaAlertMessage ?? "")
        }
        .fileImporter(
            isPresented: $showFileImporter,
            allowedContentTypes: [.data, .item],
            allowsMultipleSelection: false
        ) { result in
            handlePickedLocalFile(result)
        }
        .sheet(isPresented: $showCsvShareSheet) {
            if let url = csvShareURL {
                ActivityShareSheet(items: [url])
            }
        }
    }

    // MARK: - Top Connection Bar

    private var connectionStatusBar: some View {
        HStack(spacing: 10) {
            Circle()
                .fill(isThisConnected ? AppTheme.statusOk : (device?.isOtaRescueMode == true ? AppTheme.statusOta : AppTheme.textMuted))
                .frame(width: 8, height: 8)
            Text(isThisConnected ? ble.connectionState.label : (device?.isOtaRescueMode == true ? "OTA 救砖引导态 (请切至 OTA 标签恢复)" : ble.connectionState.label))
                .font(.system(size: 12))
                .foregroundColor(AppTheme.textSecondary)
                .lineLimit(1)
            Spacer()
            Button {
                if isThisConnected {
                    ble.disconnectActive()
                    ble.startScanning()
                    showToast("已断开连接，切回零连接广播模式")
                } else {
                    Task { await connectNow() }
                }
            } label: {
                Text(isThisConnected ? "断开" : "连接设备")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(isThisConnected ? AppTheme.statusErr : AppTheme.bgCanvas)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 5)
                    .background(Capsule().fill(isThisConnected ? AppTheme.statusErr.opacity(0.18) : AppTheme.accentTeal))
            }
            .disabled(isOtaBusy || device?.isOtaRescueMode == true)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .background(AppTheme.bgInset)
    }

    // MARK: - Tab 1: Live & Charts

    private var liveTabContent: some View {
        VStack(spacing: 12) {
            // Hero 3-parameter card
            VStack(spacing: 12) {
                HStack {
                    Text("实时环境监测")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundColor(AppTheme.textPrimary)
                    Spacer()
                    Button(store.tempUnit.label) { store.toggleTempUnit() }
                        .font(.system(size: 11, weight: .bold))
                        .foregroundColor(AppTheme.accentTemp)
                        .padding(.horizontal, 8).padding(.vertical, 3)
                        .background(Capsule().fill(AppTheme.accentTempDim))
                    Button(store.pressureUnit.label) { store.cyclePressureUnit() }
                        .font(.system(size: 11, weight: .bold))
                        .foregroundColor(AppTheme.accentPress)
                        .padding(.horizontal, 8).padding(.vertical, 3)
                        .background(Capsule().fill(AppTheme.accentPressDim))
                }

                HStack(spacing: 8) {
                    heroTile("温度", EnvPhysics.formatTemp(device?.tempC, unit: store.tempUnit), store.tempUnit.label, AppTheme.accentTemp, AppTheme.accentTempDim)
                    heroTile("湿度", EnvPhysics.formatRh(device?.rhPct), "%RH", AppTheme.accentRh, AppTheme.accentRhDim)
                    heroTile("气压", EnvPhysics.formatPressure(device?.pressHpa, unit: store.pressureUnit), store.pressureUnit.label, AppTheme.accentPress, AppTheme.accentPressDim)
                }

                // 6 Derived Psychrometrics
                let t = device?.tempC
                let rh = device?.rhPct
                let p = device?.pressHpa
                LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 8) {
                    derivedChip("露点温度", (t != nil && rh != nil) ? "\(EnvPhysics.formatTemp(EnvPhysics.dewPointC(tempC: t!, rhPct: rh!), unit: store.tempUnit)) \(store.tempUnit.label)" : "--")
                    derivedChip("湿球温度", (t != nil && rh != nil) ? "\(EnvPhysics.formatTemp(EnvPhysics.wetBulbC(tempC: t!, rhPct: rh!), unit: store.tempUnit)) \(store.tempUnit.label)" : "--")
                    derivedChip("绝对湿度", (t != nil && rh != nil) ? String(format: "%.2f g/m³", EnvPhysics.absoluteHumidityGm3(tempC: t!, rhPct: rh!)) : "--")
                    derivedChip("饱和差 VPD", (t != nil && rh != nil) ? String(format: "%.2f kPa", EnvPhysics.vpdKpa(tempC: t!, rhPct: rh!)) : "--")
                    derivedChip("密度高度", (t != nil && rh != nil && p != nil) ? {
                        let da = Int(EnvPhysics.densityAltitudeMeters(tempC: t!, rhPct: rh!, pressHpa: p!))
                        return "\(da >= 0 ? "+" : "")\(da) m"
                    }() : "--")
                    derivedChip("电池电量", device?.vbatMv != nil ? String(format: "%.2fV (%d%%)", Double(device!.vbatMv!) / 1000.0, device?.vbatPct ?? 0) : "--")
                }
            }
            .tacticalCard()

            // Quick Actions Row
            HStack(spacing: 8) {
                actionButton("立即采样", icon: "waveform.path.ecg") {
                    runConnectedAction("立即采样") {
                        await ble.sendConfigCommand(TangoProtocol.buildCmdForceMeasure())
                    }
                }
                actionButton("声光找设备", icon: "flashlight.on.fill") {
                    runConnectedAction("视觉识别闪烁") {
                        await ble.triggerVisualIdentify()
                    }
                }
            }

            HStack(spacing: 8) {
                actionButton(
                    ble.historySyncProgress != nil
                        ? "同步中 \(ble.historySyncProgress!.current)/\(ble.historySyncProgress!.total)"
                        : "同步 72h 日志",
                    icon: "arrow.triangle.2.circlepath"
                ) {
                    Task {
                        guard await ensureConnected() else { return }
                        showToast("开始拉取板载 DataFlash 历史记录…")
                        let count = await ble.syncDevice72hHistory()
                        if count > 0 {
                            showToast("已同步 \(count) 条板载历史记录")
                        } else if count == 0 {
                            showToast("设备板载暂无待同步日志")
                        } else {
                            showToast("同步失败，请重试")
                        }
                    }
                }
                actionButton("导出 CSV", icon: "square.and.arrow.up") {
                    exportHistoryCsv()
                }
            }

            // Time window selector
            let windowed = filteredHistory()
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("趋势曲线 · \(windowed.count) 点 (拖动查值)")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(AppTheme.textSecondary)
                    Spacer()
                    HStack(spacing: 4) {
                        ForEach(TimeWindow.allCases, id: \.self) { w in
                            Button(w.rawValue) { chartWindow = w }
                                .font(.system(size: 11, weight: chartWindow == w ? .bold : .regular))
                                .foregroundColor(chartWindow == w ? AppTheme.accentTeal : AppTheme.textMuted)
                                .padding(.horizontal, 7).padding(.vertical, 3)
                                .background(Capsule().fill(chartWindow == w ? AppTheme.accentTealDim : Color.clear))
                        }
                    }
                }

                let pDecimals: Int = (store.pressureUnit == .inHg ? 3 : (store.pressureUnit == .mmHg ? 1 : 2))
                EnvTrendChartView(
                    title: "温度曲线",
                    unit: store.tempUnit.label,
                    accent: AppTheme.accentTemp,
                    decimals: 2,
                    points: windowed.compactMap { pt in
                        pt.tempC.map { ChartSamplePoint(timestamp: pt.timestamp, value: EnvPhysics.convertTemp($0, to: store.tempUnit)) }
                    }
                )
                EnvTrendChartView(
                    title: "相对湿度曲线",
                    unit: "%RH",
                    accent: AppTheme.accentRh,
                    decimals: 2,
                    points: windowed.compactMap { pt in
                        pt.rhPct.map { ChartSamplePoint(timestamp: pt.timestamp, value: $0) }
                    }
                )
                EnvTrendChartView(
                    title: "本站气压曲线",
                    unit: store.pressureUnit.label,
                    accent: AppTheme.accentPress,
                    decimals: pDecimals,
                    points: windowed.compactMap { pt in
                        pt.pressHpa.map { ChartSamplePoint(timestamp: pt.timestamp, value: EnvPhysics.convertPressure($0, to: store.pressureUnit)) }
                    }
                )
            }
        }
    }

    // MARK: - Tab 2: Control & Calibration

    private var controlTabContent: some View {
        let cfg = device?.configSnapshot
        return VStack(spacing: 12) {
            // Identity card
            VStack(alignment: .leading, spacing: 6) {
                Text("设备身份与固件信息")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(AppTheme.textPrimary)
                Text("""
                产品型号 : \(device?.modelName ?? "HENRICH-ENV-STD")
                固件版本 : \(device?.firmwareVersion ?? "连接后自动读取") \(device?.buildInfo ?? "")
                产品四元组: Series=0x\(String(format: "%04X", device?.seriesId ?? 0x0400)) · HW=0x\(String(format: "%02X", device?.hwRev ?? 0x10)) · SKU=0x\(String(format: "%04X", device?.customerSku ?? 0))
                主控芯片 : \(TangoProtocol.mcuName(device?.mcuArch ?? TangoProtocol.mcuCh592)) (\(device?.hwRevStr ?? "PCB V1.0"))
                绑定令牌 : 0x\(String(format: "%04X", device?.bindToken ?? 0)) | 板载日志: \(cfg?.logCount ?? 0) 条
                """)
                .font(.system(size: 11, design: .monospaced))
                .foregroundColor(AppTheme.textSecondary)
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 10).fill(AppTheme.bgInset))
            }
            .tacticalCard()

            // Sample Interval & TX Power
            VStack(alignment: .leading, spacing: 10) {
                Text("采样周期与射频功率")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(AppTheme.textPrimary)

                Text("当前采样周期：\(cfg?.sampleIntervalS ?? 0) 秒\(cfg?.emergencyMode == true ? " (低电应急降频中)" : "")")
                    .font(.system(size: 12))
                    .foregroundColor(AppTheme.textSecondary)

                HStack(spacing: 6) {
                    ForEach([2, 5, 10, 30, 60], id: \.self) { sec in
                        let active = cfg?.sampleIntervalS == sec
                        Button("\(sec)s") {
                            runConnectedAction("设置采样周期 \(sec)s") {
                                await ble.sendConfigCommand(TangoProtocol.buildCmdSampleInterval(sec))
                            }
                        }
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(active ? AppTheme.bgCanvas : AppTheme.textPrimary)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 7)
                        .background(RoundedRectangle(cornerRadius: 9).fill(active ? AppTheme.accentTeal : AppTheme.bgInset))
                    }
                }

                let pwrLabels = ["-10 dBm", "-5 dBm", "0 dBm", "+3 dBm"]
                Text("蓝牙发射功率：\(pwrLabels[min(3, max(0, cfg?.txPowerIdx ?? 2))])")
                    .font(.system(size: 12))
                    .foregroundColor(AppTheme.textSecondary)

                HStack(spacing: 6) {
                    ForEach(0..<4, id: \.self) { idx in
                        let active = cfg?.txPowerIdx == idx
                        Button(pwrLabels[idx]) {
                            runConnectedAction("设置功率 \(pwrLabels[idx])") {
                                await ble.sendConfigCommand(TangoProtocol.buildCmdTxPower(idx))
                            }
                        }
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundColor(active ? AppTheme.bgCanvas : AppTheme.textPrimary)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 7)
                        .background(RoundedRectangle(cornerRadius: 9).fill(active ? AppTheme.accentTeal : AppTheme.bgInset))
                    }
                }
            }
            .tacticalCard()

            // Feature Switches & Heater
            VStack(alignment: .leading, spacing: 10) {
                Text("工作模式与除湿维护")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(AppTheme.textPrimary)

                Toggle("静音免打扰模式 (关闭 LED 闪烁)", isOn: $silentOn)
                    .tint(AppTheme.accentTeal)
                    .font(.system(size: 13))
                    .foregroundColor(AppTheme.textPrimary)
                    .onChange(of: silentOn) { val in
                        guard isThisConnected, cfg?.silentMode != val else { return }
                        runConnectedAction("静音模式") {
                            await ble.sendConfigCommand(TangoProtocol.buildCmdSilentMode(val))
                        }
                    }

                Toggle("Kestrel 协议兼容模式", isOn: $kestrelOn)
                    .tint(AppTheme.accentTeal)
                    .font(.system(size: 13))
                    .foregroundColor(AppTheme.textPrimary)
                    .onChange(of: kestrelOn) { val in
                        guard isThisConnected, cfg?.kestrelCompat != val else { return }
                        runConnectedAction("Kestrel 兼容开关") {
                            await ble.sendConfigCommand(TangoProtocol.buildCmdAdvancedSwitches(kestrelEn: val, autoHeaterEn: autoHeaterOn, osrIdx: osrIdx))
                        }
                    }

                Toggle("高湿自动防结露加热", isOn: $autoHeaterOn)
                    .tint(AppTheme.accentTeal)
                    .font(.system(size: 13))
                    .foregroundColor(AppTheme.textPrimary)
                    .onChange(of: autoHeaterOn) { val in
                        guard isThisConnected, cfg?.autoHeater != val else { return }
                        runConnectedAction("自动防结露开关") {
                            await ble.sendConfigCommand(TangoProtocol.buildCmdAdvancedSwitches(kestrelEn: kestrelOn, autoHeaterEn: val, osrIdx: osrIdx))
                        }
                    }

                HStack(spacing: 8) {
                    actionButton("手动加热除湿 (1s)", icon: "flame.fill") {
                        runConnectedAction("SHT40 高功率加热") {
                            await ble.sendConfigCommand(TangoProtocol.buildCmdTriggerHeater(profile: 1))
                        }
                    }
                    actionButton("校对设备时钟", icon: "clock.arrow.circlepath") {
                        runConnectedAction("同步 Unix 时间") {
                            await ble.sendConfigCommand(TangoProtocol.buildCmdSyncUnixTimeNow())
                        }
                    }
                }
            }
            .tacticalCard()

            // 3-Axis Calibration
            VStack(alignment: .leading, spacing: 10) {
                Text("三路传感器偏移校准")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(AppTheme.textPrimary)

                HStack(spacing: 8) {
                    calibField("温度 (°C)", text: $tempOffText)
                    calibField("湿度 (%RH)", text: $rhOffText)
                    calibField("气压 (hPa)", text: $pressOffText)
                }

                HStack(spacing: 8) {
                    actionButton("写入校准偏移", icon: "checkmark.circle.fill") {
                        let t = Double(tempOffText) ?? 0
                        let r = Double(rhOffText) ?? 0
                        let p = Double(pressOffText) ?? 0
                        runConnectedAction("写入三路校准") {
                            await ble.sendConfigCommand(TangoProtocol.buildCmdCalibrationOffsets(tempOffsetC: t, rhOffsetPct: r, pressOffsetHpa: p))
                        }
                    }
                    actionButton("一键归零", icon: "arrow.counterclockwise") {
                        tempOffText = "0.00"; rhOffText = "0.00"; pressOffText = "0.00"
                        runConnectedAction("校准归零") {
                            await ble.sendConfigCommand(TangoProtocol.buildCmdCalibrationOffsets(tempOffsetC: 0, rhOffsetPct: 0, pressOffsetHpa: 0))
                        }
                    }
                }
            }
            .tacticalCard()

            // Bind Token & Danger Zone
            VStack(alignment: .leading, spacing: 10) {
                Text("私有绑定与维护")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(AppTheme.textPrimary)

                HStack(spacing: 8) {
                    TextField("4位十六进制 (如 1A2B)", text: $bindTokenText)
                        .font(.system(size: 13, design: .monospaced))
                        .foregroundColor(AppTheme.textPrimary)
                        .padding(9)
                        .background(RoundedRectangle(cornerRadius: 8).fill(AppTheme.bgInset))
                        .textInputAutocapitalization(.characters)

                    Button("设置令牌") {
                        let clean = bindTokenText.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard let val = UInt16(clean, radix: 16) else {
                            showToast("请输入有效的 4 位十六进制令牌（0000~FFFF）")
                            return
                        }
                        runConnectedAction("更新私有绑定令牌") {
                            await ble.sendConfigCommand(TangoProtocol.buildCmdBindToken(val))
                        }
                    }
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(AppTheme.bgCanvas)
                    .padding(.horizontal, 14).padding(.vertical, 9)
                    .background(RoundedRectangle(cornerRadius: 8).fill(AppTheme.accentTeal))
                }

                HStack(spacing: 8) {
                    actionButton("清空板载日志", icon: "trash") {
                        runConnectedAction("清空板载日志") {
                            await ble.sendConfigCommand(TangoProtocol.buildCmdClearHistory())
                        }
                    }
                    Button {
                        showFactoryResetAlert = true
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "exclamationmark.triangle.fill")
                            Text("恢复出厂")
                        }
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(AppTheme.statusErr)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                        .background(RoundedRectangle(cornerRadius: 10).fill(AppTheme.statusErr.opacity(0.16)))
                    }
                }
            }
            .tacticalCard()
        }
    }

    // MARK: - Tab 3: OTA Upgrade (ZERO URLS EXPOSED)

    private var otaTabContent: some View {
        let hardGateTxt = (((device?.capsFlags ?? 0) & 0x02) != 0 || device?.isOtaRescueMode == true)
            ? "已启用 TG58 + CRC32 硬门禁" : "连接或升级时自动核验"

        return VStack(spacing: 12) {
            // OTA Device Identity Card
            VStack(alignment: .leading, spacing: 6) {
                Text("目标设备升级身份")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(AppTheme.textPrimary)
                Text("""
                当前设备 : \(device?.displayName ?? "--") (ID \(device?.shortIdHex ?? "--"))
                当前版本 : \(device?.firmwareVersion ?? (device?.isOtaRescueMode == true ? "OTA 救砖引导态" : "连接后自动读取"))
                产品通道 : henrich_env_sub\(device?.customerSku ?? 0) (Series 0x\(String(format: "%04X", device?.seriesId ?? 0x0400)) · HW 0x\(String(format: "%02X", device?.hwRev ?? 0x10)))
                主控芯片 : \(TangoProtocol.mcuName(device?.mcuArch ?? TangoProtocol.mcuCh592))
                安全门禁 : \(hardGateTxt)
                """)
                .font(.system(size: 11, design: .monospaced))
                .foregroundColor(AppTheme.textSecondary)
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 10).fill(AppTheme.bgInset))
            }
            .tacticalCard()

            // Cloud OTA Interface Card (Zero Exposed Links)
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Image(systemName: "icloud.and.arrow.down.fill")
                        .foregroundColor(AppTheme.accentTeal)
                    Text("官方云端无线升级")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundColor(AppTheme.textPrimary)
                    Spacer()
                    StatusPill(text: "专属通道", fg: AppTheme.accentTeal, bg: AppTheme.accentTealDim)
                }

                Text(cloudStatusText)
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundColor(AppTheme.textSecondary)
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 10).fill(AppTheme.bgInset))

                HStack(spacing: 8) {
                    Button {
                        checkCloudUpdates()
                    } label: {
                        HStack(spacing: 5) {
                            if isCheckingCloud {
                                ProgressView().tint(AppTheme.accentTeal).scaleEffect(0.8)
                            } else {
                                Image(systemName: "magnifyingglass")
                            }
                            Text(isCheckingCloud ? "查询中…" : "检查云端新版本")
                        }
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(AppTheme.accentTeal)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                        .background(RoundedRectangle(cornerRadius: 10).fill(AppTheme.accentTealDim))
                    }
                    .disabled(isCheckingCloud || isOtaBusy)

                    Button {
                        showCloudOtaConfirm = true
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "arrow.up.circle.fill")
                            Text("一键云端升级")
                        }
                        .font(.system(size: 12, weight: .bold))
                        .foregroundColor(AppTheme.bgCanvas)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                        .background(RoundedRectangle(cornerRadius: 10).fill(
                            (latestCloudRelease != nil && !isOtaBusy) ? AppTheme.accentTeal : AppTheme.textMuted.opacity(0.4)
                        ))
                    }
                    .disabled(latestCloudRelease == nil || isOtaBusy)
                }
            }
            .tacticalCard()

            // Local Offline Firmware Card
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Image(systemName: "doc.zipper")
                        .foregroundColor(AppTheme.accentRh)
                    Text("本地离线固件升级 (.hex / .bin)")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundColor(AppTheme.textPrimary)
                }

                Text(localFileStatusText)
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundColor(AppTheme.textSecondary)
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 10).fill(AppTheme.bgInset))

                HStack(spacing: 8) {
                    Button {
                        showFileImporter = true
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "folder.badge.plus")
                            Text("选取本地固件")
                        }
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(AppTheme.accentRh)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                        .background(RoundedRectangle(cornerRadius: 10).fill(AppTheme.accentRhDim))
                    }
                    .disabled(isOtaBusy)

                    Button {
                        if let data = localFwData {
                            startOtaTransfer(rawData: data, expectedCloudSha256: nil)
                        }
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "bolt.horizontal.circle.fill")
                            Text("刷入本地固件")
                        }
                        .font(.system(size: 12, weight: .bold))
                        .foregroundColor(AppTheme.bgCanvas)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                        .background(RoundedRectangle(cornerRadius: 10).fill(
                            (localFwData != nil && !isOtaBusy) ? AppTheme.accentRh : AppTheme.textMuted.opacity(0.4)
                        ))
                    }
                    .disabled(localFwData == nil || isOtaBusy)
                }
            }
            .tacticalCard()

            // Live OTA Progress & Log Console
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text(otaPhase)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(AppTheme.textPrimary)
                    Spacer()
                    Text("\(otaProgress)%")
                        .font(.system(size: 14, weight: .bold, design: .monospaced))
                        .foregroundColor(AppTheme.accentTeal)
                }

                ProgressView(value: Double(otaProgress), total: 100.0)
                    .tint(AppTheme.accentTeal)

                Text(otaLogs.joined(separator: "\n"))
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundColor(AppTheme.textSecondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
                    .background(RoundedRectangle(cornerRadius: 10).fill(AppTheme.bgInset))
            }
            .tacticalCard()
        }
    }

    // MARK: - Subviews Helpers

    private func heroTile(_ title: String, _ value: String, _ unit: String, _ accent: Color, _ bg: Color) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.system(size: 11))
                .foregroundColor(AppTheme.textSecondary)
            Text(value)
                .font(.system(size: 22, weight: .bold, design: .rounded))
                .foregroundColor(accent)
                .minimumScaleFactor(0.65)
                .lineLimit(1)
            Text(unit)
                .font(.system(size: 10, weight: .semibold))
                .foregroundColor(accent.opacity(0.85))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 12).fill(bg.opacity(0.75)))
    }

    private func derivedChip(_ label: String, _ val: String) -> some View {
        HStack {
            Text(label)
                .font(.system(size: 11))
                .foregroundColor(AppTheme.textMuted)
            Spacer()
            Text(val)
                .font(.system(size: 12, weight: .semibold, design: .monospaced))
                .foregroundColor(AppTheme.textPrimary)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(RoundedRectangle(cornerRadius: 8).fill(AppTheme.bgInset))
    }

    private func calibField(_ label: String, text: Binding<String>) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label)
                .font(.system(size: 11))
                .foregroundColor(AppTheme.textSecondary)
            TextField("0.00", text: text)
                .keyboardType(.numbersAndPunctuation)
                .font(.system(size: 13, design: .monospaced))
                .foregroundColor(AppTheme.textPrimary)
                .padding(8)
                .background(RoundedRectangle(cornerRadius: 8).fill(AppTheme.bgInset))
        }
    }

    private func actionButton(_ title: String, icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: icon)
                    .font(.system(size: 12))
                Text(title)
                    .font(.system(size: 12, weight: .semibold))
                    .lineLimit(1)
            }
            .foregroundColor(AppTheme.textPrimary)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 10)
            .background(RoundedRectangle(cornerRadius: 10).fill(AppTheme.bgCardElevated))
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(AppTheme.strokeSubtle, lineWidth: 1))
        }
    }

    // MARK: - Actions & Logic

    private func filteredHistory() -> [EnvHistoryPoint] {
        let all = store.history(for: deviceId)
        let cutoff = Date().addingTimeInterval(-chartWindow.seconds)
        let filtered = all.filter { $0.timestamp >= cutoff }
        return filtered.isEmpty ? Array(all.suffix(120)) : filtered
    }

    private func syncControlInputsFromDevice() {
        guard let cfg = device?.configSnapshot else { return }
        silentOn = cfg.silentMode
        kestrelOn = cfg.kestrelCompat
        autoHeaterOn = cfg.autoHeater
        osrIdx = cfg.hp203bOsrIdx
        if !loadedConfigOnce {
            tempOffText = String(format: "%.2f", cfg.tempOffsetC)
            rhOffText = String(format: "%.2f", cfg.rhOffsetPct)
            pressOffText = String(format: "%.2f", cfg.pressOffsetHpa)
            bindTokenText = String(format: "%04X", cfg.bindToken)
            loadedConfigOnce = true
        }
    }

    private func connectNow() async {
        let ok = await ble.connectAndRefresh(deviceId: deviceId)
        if ok {
            loadedConfigOnce = false
            syncControlInputsFromDevice()
            showToast("连接成功，已同步设备状态")
        } else {
            showToast("连接失败，请靠近传感器重试")
            ble.startScanning()
        }
    }

    private func ensureConnected() async -> Bool {
        if isThisConnected { return true }
        let ok = await ble.connectAndRefresh(deviceId: deviceId)
        if !ok {
            showToast("请先连接传感器后再执行操作")
            ble.startScanning()
        }
        return ok
    }

    private func runConnectedAction(_ label: String, block: @escaping () async -> Bool) {
        Task {
            guard await ensureConnected() else { return }
            let ok = await block()
            showToast(ok ? "\(label)：成功" : "\(label)：失败")
        }
    }

    private func checkCloudUpdates() {
        guard !isOtaBusy else { return }
        isCheckingCloud = true
        latestCloudRelease = nil
        cloudStatusText = "正在连接官方云端固件服务查询最新版本…"
        appendOtaLog("开始查询云端专属升级通道 (Series 0x0400)…")

        Task {
            let res = await cloudProvider.checkLatestFirmware(
                seriesId: device?.seriesId ?? TangoProtocol.tangoSeriesHenrichEnv,
                hwRev: device?.hwRev ?? 0x10,
                customerSku: device?.customerSku ?? 0x0000,
                mcuArch: device?.mcuArch ?? TangoProtocol.mcuCh592
            )
            isCheckingCloud = false
            switch res {
            case .available(let rel, let updated):
                latestCloudRelease = rel
                let curVer = device?.firmwareVersion
                let cmp: String
                if let curVer, !curVer.isEmpty {
                    let c = TangoProtocol.compareVersions(rel.version, curVer)
                    cmp = c > 0 ? "发现新版本 (可立即升级)" : (c == 0 ? "当前已是最新版本 (支持重刷)" : "云端版本较旧 (仅建议救砖回退)")
                } else {
                    cmp = "可立即下载升级"
                }
                cloudStatusText = """
                状态     : \(cmp)
                云端版本 : v\(rel.version) (\(rel.releaseDate))
                适用通道 : \(rel.seriesName) · \(rel.subName)
                更新日志 : \(rel.releaseNotes)
                目录更新 : \(updated)
                """
                appendOtaLog("云端查询成功：v\(rel.version) (\(rel.releaseDate))，已启用 6 道安全校验。")
            case .noReleaseYet(let chKey, let updated):
                cloudStatusText = "官方云端通道 (\(chKey)) 暂未发布新固件。\n目录同步时间：\(updated)\n您也可使用下方「本地离线固件」进行升级。"
                appendOtaLog("云端通道暂未发现待发布固件。")
            case .failed(let safeMsg):
                cloudStatusText = safeMsg
                appendOtaLog(safeMsg)
            }
        }
    }

    private func startCloudOtaFlow(release: CloudFirmwareRelease) {
        guard !isOtaBusy else { return }
        isOtaBusy = true
        otaPhase = "正在下载官方云端固件…"
        otaProgress = 2
        appendOtaLog("正在从官方云端服务下载 v\(release.version)…")

        Task {
            let dl = await cloudProvider.downloadFirmware(release: release) { pct in
                Task { @MainActor in
                    self.otaProgress = min(10, max(2, pct / 10))
                }
            }
            switch dl {
            case .failure(let err):
                isOtaBusy = false
                otaPhase = "下载失败"
                appendOtaLog("失败：\(err.localizedDescription)")
                otaAlertTitle = "云端下载失败"
                otaAlertMessage = err.localizedDescription
            case .success(let data):
                appendOtaLog("固件下载完成 (\(data.count) B)，开始执行 6 道安全闸门与 BLE 刷写…")
                isOtaBusy = false
                startOtaTransfer(rawData: data, expectedCloudSha256: release.expectedSha256)
            }
        }
    }

    private func handlePickedLocalFile(_ result: Result<[URL], Error>) {
        switch result {
        case .failure:
            showToast("未选取固件文件")
        case .success(let urls):
            guard let url = urls.first else { return }
            let accessed = url.startAccessingSecurityScopedResource()
            defer { if accessed { url.stopAccessingSecurityScopedResource() } }

            guard let data = try? Data(contentsOf: url), !data.isEmpty else {
                showToast("读取固件文件失败")
                return
            }
            let name = url.lastPathComponent
            let target = DeviceIdentityTarget(
                seriesId: device?.seriesId ?? TangoProtocol.tangoSeriesHenrichEnv,
                hwRev: device?.hwRev ?? 0x10,
                customerSku: device?.customerSku ?? 0x0000,
                mcuArch: device?.mcuArch ?? TangoProtocol.mcuCh592
            )
            switch TangoFirmwareValidator.validateSixGates(rawFileData: data, target: target, expectedSha256: nil) {
            case .valid(let img):
                localFwData = data
                localFwName = name
                localFileStatusText = String(
                    format: "已通过 6 道预检：%@\n版本 v%@ · %d B · CRC32=0x%08X\n目标 %@ · Series 0x%04X",
                    name, img.header.fwVersionString, img.payload.count, img.calculatedCrc32,
                    TangoProtocol.mcuName(img.header.mcuArch), img.header.seriesId
                )
                appendOtaLog("本地固件校验通过：\(name) (v\(img.header.fwVersionString))")
            case .rejected(let gate, let reason):
                localFwData = nil
                localFwName = nil
                localFileStatusText = "已拦截 [\(name)]：\n[\(gate)] \(reason)"
                appendOtaLog("拦截本地文件 [\(gate)]: \(reason)")
            }
        }
    }

    private func startOtaTransfer(rawData: Data, expectedCloudSha256: String?) {
        guard !isOtaBusy else { return }
        let target = DeviceIdentityTarget(
            seriesId: device?.seriesId ?? TangoProtocol.tangoSeriesHenrichEnv,
            hwRev: device?.hwRev ?? 0x10,
            customerSku: device?.customerSku ?? 0x0000,
            mcuArch: device?.mcuArch ?? TangoProtocol.mcuCh592
        )
        let alreadyOta = device?.isOtaRescueMode == true

        isOtaBusy = true
        Task {
            let engine = WchBleOtaEngine(ble: ble)
            let res = await engine.performOtaUpgrade(
                targetDeviceId: deviceId,
                alreadyInOtaMode: alreadyOta,
                rawFirmwareData: rawData,
                expectedCloudSha256: expectedCloudSha256,
                knownTargetIdentity: target
            ) { upd in
                self.otaPhase = upd.phase
                self.otaProgress = upd.progressPct
                self.appendOtaLog("[\(upd.progressPct)%] \(upd.phase): \(upd.detail)")
            }

            isOtaBusy = false
            switch res {
            case .success(let msg):
                otaAlertTitle = "OTA 升级成功"
                otaAlertMessage = msg
                ble.startScanning()
            case .failure(let err):
                otaPhase = "升级中止"
                appendOtaLog("升级中止：\(err.localizedDescription)")
                otaAlertTitle = "升级未完成"
                otaAlertMessage = err.localizedDescription
                ble.startScanning()
            }
        }
    }

    private func appendOtaLog(_ line: String) {
        let fmt = DateFormatter()
        fmt.dateFormat = "HH:mm:ss"
        otaLogs.append("[\(fmt.string(from: Date()))] \(line)")
        if otaLogs.count > 40 {
            otaLogs.removeFirst(otaLogs.count - 40)
        }
    }

    private func exportHistoryCsv() {
        let history = store.history(for: deviceId)
        guard !history.isEmpty else {
            showToast("当前暂无可导出的历史数据")
            return
        }
        let devName = (device?.displayName ?? "HenrichEnv").replacingOccurrences(of: "[^A-Za-z0-9_-]", with: "_", options: .regularExpression)
        let fmt = DateFormatter()
        fmt.dateFormat = "yyyy-MM-dd HH:mm:ss"
        var lines = ["Timestamp,Temp_C,Humidity_RH,StationPressure_hPa,DewPoint_C,DensityAltitude_m,Battery_mV,Source"]
        for pt in history {
            let dp = (pt.tempC != nil && pt.rhPct != nil) ? String(format: "%.2f", EnvPhysics.dewPointC(tempC: pt.tempC!, rhPct: pt.rhPct!)) : ""
            let da = (pt.tempC != nil && pt.rhPct != nil && pt.pressHpa != nil) ? String(format: "%.1f", EnvPhysics.densityAltitudeMeters(tempC: pt.tempC!, rhPct: pt.rhPct!, pressHpa: pt.pressHpa!)) : ""
            let tStr = pt.tempC.map { String(format: "%.2f", $0) } ?? ""
            let rStr = pt.rhPct.map { String(format: "%.2f", $0) } ?? ""
            let pStr = pt.pressHpa.map { String(format: "%.2f", $0) } ?? ""
            let bStr = pt.vbatMv.map(String.init) ?? ""
            let src = pt.fromDeviceLog ? "DeviceFlash72h" : "LiveBLE"
            lines.append("\(fmt.string(from: pt.timestamp)),\(tStr),\(rStr),\(pStr),\(dp),\(da),\(bStr),\(src)")
        }

        let fileUrl = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(devName)_\(Int(Date().timeIntervalSince1970)).csv")
        do {
            try lines.joined(separator: "\n").write(to: fileUrl, atomically: true, encoding: .utf8)
            csvShareURL = fileUrl
            showCsvShareSheet = true
        } catch {
            showToast("导出 CSV 失败")
        }
    }

    private func showToast(_ msg: String) {
        withAnimation { toastMessage = msg }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.4) {
            if toastMessage == msg {
                withAnimation { toastMessage = nil }
            }
        }
    }
}

struct ActivityShareSheet: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}
