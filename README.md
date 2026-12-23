# Henrich 环境传感器 iOS 伴侣软件 (`HenrichEnvIOS`)

与 Android 版 **HenrichEnvApp** 100% 协议对齐的原生 SwiftUI + CoreBluetooth iOS 客户端（iOS 16.0+，零第三方依赖），内置 **GitHub Actions 云端自动构建 `.ipa` 工作流**。

---

## 核心功能（与 Android 同款）

1. **Ruuvi 风格多传感器零连接实时看板**
   - 开启 `CBCentralManagerScanOptionAllowDuplicatesKey` 持续接收 BLE 广播，无需连接即可实时刷新 **温度（°C / °F）**、**相对湿度（%RH）**、**本站气压（hPa / inHg / mmHg）**、电池电压/电量、RSSI 与工作状态徽标。
   - 自动解析 `CID=0x4954` 的 21B `ADV_IND` 传感器广播（CRC16-CCITT 校验）与 8B `SCAN_RSP` 四元组，自动屏蔽非本系列设备（如 ABBM）。

2. **气象派生指标、交互趋势曲线与 72h 日志导出**
   - 实时计算 **露点温度**、**湿球温度**、**绝对湿度**、**VPD** 与 **密度高度**。
   - 三路原生 SwiftUI `Canvas` 交互趋势图（支持 `10分 / 1小时 / 24小时 / 72小时` 切换，**手指按住拖动实时查值**）。
   - 支持同步设备 DataFlash 72 小时离线记录并调用 iOS 原生分享面板导出标准 `.csv`。

3. **设备控制与传感器现场校准（`0xFFE0 / 0xFFE1 / 12630102`）**
   - 采样间隔（`2s/5s/10s/30s/60s`）、发射功率（`-10/-5/0/+3 dBm`）、三路偏移校准与一键归零。
   - 静音免打扰、Kestrel 兼容开关、自动防结露加热、手动 SHT40 1s 高功率加热除湿、校对 Unix 时钟、私有绑定令牌（`BindToken`）、声光找设备与恢复出厂。

4. **集成 WCH 双区 BLE OTA + 私有云端升级接口**
   - **云端升级接口**：内置 `FirmwareCloudProvider` 对接 `Series_ID = 0x0400` 专属通道，界面、日志、异常及编译产物均**零明文链接外泄**。
   - **本地离线升级**：通过 iOS 原生文件选择器导入 `.hex` / `.bin` 固件包。
   - **6 道互斥闸门 + 设备端 TG58 硬门禁**：完整校验非 ZIP/ABBM、非 ARM 镜像、地址边界 `[0x1000..0x3C000)`、SHA-256、`0x1010` 处 `TG58` 四元组及全镜像 IEEE CRC32，支持 `OTAOTA_OTAOTA_OTA`（`0xFEE0`）救砖态直连恢复。

---

## 如何在 GitHub Actions 一键打包 `.ipa`

### 方式一：零证书直接构建（推荐，开箱即用）
1. 在 GitHub 新建一个仓库（公开或私有均可），将本 `HenrichEnvIOS` 目录内的所有文件（务必包含 `.github/workflows/build-ios-ipa.yml`）推送到仓库 `main` 分支。
2. 推送后 GitHub Actions 会自动触发 **Build Henrich iOS IPA**（也可在仓库 `Actions` 页面点击 **Run workflow** 手动触发）。
3. 约 2 分钟后在运行结果的 **Artifacts** 区域下载 `HenrichEnv_v1.0.0_unsigned.ipa` 及 `.sha256` 校验文件。
4. 安装到 iPhone：
   - **TrollStore（巨魔商店）**：直接永久免签安装。
   - **Sideloadly / AltStore / SideStore / 爱思助手 / 轻松签**：用自己的免费 Apple ID 签名即可安装到任意 iPhone。

### 方式二：配置 Apple 开发者证书自动签名（可选）
若您拥有 Apple Developer 账号（99 美元/年），可在仓库 `Settings -> Secrets and variables -> Actions` 中添加以下 4 个 Secrets：
- `IOS_P12_BASE64`：Distribution / Ad-Hoc `.p12` 证书的 Base64 编码
- `IOS_P12_PASSWORD`：`.p12` 证书导出密码
- `IOS_MOBILEPROVISION_BASE64`：对应 `com.henrich.envsensor` 的 `.mobileprovision` 描述文件 Base64 编码
- `IOS_TEAM_ID`：10 位 Apple Team ID

配置后在 `Actions -> Build Henrich iOS IPA -> Run workflow` 选择 `signed_adhoc`，即可直接产出已签名的 `HenrichEnv_v1.0.0_signed.ipa`。
