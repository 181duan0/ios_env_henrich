import Foundation

enum TempUnit: String, CaseIterable {
    case celsius = "C"
    case fahrenheit = "F"

    var label: String {
        self == .celsius ? "°C" : "°F"
    }
}

enum PressureUnit: String, CaseIterable {
    case hpa = "hPa"
    case inHg = "inHg"
    case mmHg = "mmHg"

    var label: String { rawValue }

    var next: PressureUnit {
        switch self {
        case .hpa: return .inHg
        case .inHg: return .mmHg
        case .mmHg: return .hpa
        }
    }
}

enum EnvPhysics {
    static func convertTemp(_ tempC: Double, to unit: TempUnit) -> Double {
        unit == .fahrenheit ? (tempC * 9.0 / 5.0 + 32.0) : tempC
    }

    static func convertPressure(_ pressHpa: Double, to unit: PressureUnit) -> Double {
        switch unit {
        case .hpa: return pressHpa
        case .inHg: return pressHpa * 0.0295299830714
        case .mmHg: return pressHpa * 0.750061561303
        }
    }

    /// Magnus-Tetens 露点温度 (°C)
    static func dewPointC(tempC: Double, rhPct: Double) -> Double {
        let rh = min(100.0, max(0.1, rhPct))
        let a = 17.625
        let b = 243.04
        let gamma = log(rh / 100.0) + (a * tempC) / (b + tempC)
        return (b * gamma) / (a - gamma)
    }

    /// Stull (2011) 湿球温度近似公式 (°C)
    static func wetBulbC(tempC: Double, rhPct: Double) -> Double {
        let rh = min(100.0, max(1.0, rhPct))
        return tempC * atan(0.151977 * sqrt(rh + 8.313659)) +
            atan(tempC + rh) -
            atan(rh - 1.676331) +
            0.00391838 * pow(rh, 1.5) * atan(0.023101 * rh) -
            4.686035
    }

    /// 绝对湿度 (g/m³)
    static func absoluteHumidityGm3(tempC: Double, rhPct: Double) -> Double {
        let es = 6.112 * exp((17.67 * tempC) / (tempC + 243.5))
        return (es * rhPct * 2.1674) / (273.15 + tempC)
    }

    /// 饱和水汽压差 VPD (kPa)
    static func vpdKpa(tempC: Double, rhPct: Double) -> Double {
        let esKpa = 0.61078 * exp((17.27 * tempC) / (tempC + 237.3))
        return max(0.0, esKpa * (1.0 - min(100.0, max(0.0, rhPct)) / 100.0))
    }

    /// 含水汽虚温修正的密度高度 (meters)
    static func densityAltitudeMeters(tempC: Double, rhPct: Double, pressHpa: Double) -> Double {
        let tK = tempC + 273.15
        let esHpa = 6.1078 * exp((17.27 * tempC) / (tempC + 237.3))
        let eHpa = esHpa * (min(100.0, max(0.0, rhPct)) / 100.0)
        let tvK = tK / (1.0 - (eHpa / max(100.0, pressHpa)) * (1.0 - 0.622))
        let rho = (pressHpa * 100.0) / (287.058 * tvK)
        let ratio = max(0.05, rho / 1.225)
        return 44330.77 * (1.0 - pow(ratio, 0.234969))
    }

    static func formatTemp(_ tempC: Double?, unit: TempUnit) -> String {
        guard let tempC else { return "--.-" }
        return String(format: "%.2f", convertTemp(tempC, to: unit))
    }

    static func formatRh(_ rhPct: Double?) -> String {
        guard let rhPct else { return "--.-" }
        return String(format: "%.2f", rhPct)
    }

    static func formatPressure(_ pressHpa: Double?, unit: PressureUnit) -> String {
        guard let pressHpa else { return "----.-" }
        let v = convertPressure(pressHpa, to: unit)
        switch unit {
        case .hpa: return String(format: "%.2f", v)
        case .inHg: return String(format: "%.3f", v)
        case .mmHg: return String(format: "%.1f", v)
        }
    }
}
