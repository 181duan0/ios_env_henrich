import SwiftUI

@main
struct HenrichEnvApp: App {
    @StateObject private var store = SensorStore.shared
    @StateObject private var ble = HenrichBleManager.shared

    var body: some Scene {
        WindowGroup {
            DashboardView()
                .environmentObject(store)
                .environmentObject(ble)
                .preferredColorScheme(.dark)
        }
    }
}
