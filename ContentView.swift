import SwiftUI
import Photos
import UIKit

struct ContentView: View {
    @StateObject private var server = LocalHTTPServer()
    @State private var authStatus: PHAuthorizationStatus = PHPhotoLibrary.authorizationStatus(for: .readWrite)
    @State private var keepAwake: Bool = true
    @State private var oledDimMode: Bool = false

    var body: some View {
        ZStack {
            if oledDimMode && server.isRunning {
                // Ultra-low-power OLED dim screen while keeping Wi-Fi transfer awake
                Color.black
                    .ignoresSafeArea()
                    .overlay(
                        VStack(spacing: 14) {
                            Image(systemName: "wifi")
                                .font(.system(size: 32))
                                .foregroundColor(.green.opacity(0.65))
                            Text("局域网相册服务运行中（省电黑屏）")
                                .font(.footnote)
                                .foregroundColor(.gray)
                            Text(primaryAddressText)
                                .font(.system(.callout, design: .monospaced))
                                .foregroundColor(.gray.opacity(0.8))
                            Text("配对码：\(server.pinCode)")
                                .font(.system(.caption, design: .monospaced))
                                .foregroundColor(.gray.opacity(0.65))
                            Text("轻点屏幕任意位置恢复显示")
                                .font(.caption2)
                                .foregroundColor(.gray.opacity(0.45))
                                .padding(.top, 16)
                        }
                    )
                    .onTapGesture {
                        oledDimMode = false
                    }
            } else {
                NavigationStack {
                    ScrollView {
                        VStack(spacing: 16) {
                            permissionCard
                            serverStatusCard
                            connectionInfoCard
                            controlsCard
                            logsCard
                        }
                        .padding()
                    }
                    .background(Color(.systemGroupedBackground))
                    .navigationTitle("PhotoBridge 相册助手 v1.1")
                    .navigationBarTitleDisplayMode(.inline)
                }
            }
        }
        .onAppear {
            authStatus = PHPhotoLibrary.authorizationStatus(for: .readWrite)
            if authStatus == .notDetermined {
                PhotoLibraryManager.shared.requestAuthorization { st in
                    authStatus = st
                    if st == .authorized || st == .limited {
                        server.start()
                    }
                }
            } else if authStatus == .authorized || authStatus == .limited {
                server.start()
            }
            updateIdleTimer()
        }
        .onChange(of: server.isRunning) { _ in updateIdleTimer() }
        .onChange(of: keepAwake) { _ in updateIdleTimer() }
    }

    private var primaryAddressText: String {
        if let first = server.localIPs.first {
            return "\(first):\(LocalHTTPServer.defaultHTTPPort)"
        }
        return "未检测到 Wi-Fi IP"
    }

    private func updateIdleTimer() {
        UIApplication.shared.isIdleTimerDisabled = keepAwake && server.isRunning
    }

    // MARK: Cards

    private var permissionCard: some View {
        Group {
            if authStatus != .authorized {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundColor(.orange)
                        Text(authStatus == .limited ? "当前仅授权部分照片" : "需要「完全访问照片」权限")
                            .font(.headline)
                    }
                    Text("为了在电脑上直接浏览全部照片视频、新建相册分类和批量删除，请授予本 App 完整照片库访问权限。")
                        .font(.caption)
                        .foregroundColor(.secondary)
                    Button("前往系统设置开启完全访问") {
                        if let url = URL(string: UIApplication.openSettingsURLString) {
                            UIApplication.shared.open(url)
                        }
                    }
                    .buttonStyle(.borderedProminent)
                }
                .padding()
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color(.secondarySystemGroupedBackground))
                .cornerRadius(14)
            }
        }
    }

    private var serverStatusCard: some View {
        VStack(spacing: 14) {
            HStack {
                Circle()
                    .fill(server.isRunning ? Color.green : Color.red)
                    .frame(width: 11, height: 11)
                Text(server.isRunning ? "局域网高速服务运行中" : "服务已暂停")
                    .font(.headline)
                Spacer()
                Button(server.isRunning ? "停止" : "启动") {
                    if server.isRunning {
                        server.stop()
                    } else {
                        server.start()
                    }
                }
                .buttonStyle(.borderedProminent)
                .tint(server.isRunning ? .red : .blue)
            }

            HStack {
                Image(systemName: "laptopcomputer")
                    .foregroundColor(.blue)
                Text(server.lastClientText)
                    .font(.subheadline)
                    .foregroundColor(.secondary)
                Spacer()
            }
        }
        .padding()
        .background(Color(.secondarySystemGroupedBackground))
        .cornerRadius(14)
    }

    private var connectionInfoCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("电脑端直连信息")
                    .font(.subheadline)
                    .fontWeight(.semibold)
                    .foregroundColor(.secondary)
                Spacer()
                Button("刷新 IP") {
                    server.refreshIPs()
                }
                .font(.caption)
            }

            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Wi-Fi 局域网地址")
                        .font(.caption)
                        .foregroundColor(.secondary)
                    Text(primaryAddressText)
                        .font(.system(.title3, design: .monospaced))
                        .fontWeight(.bold)
                        .textSelection(.enabled)
                }
                Spacer()
            }
            .padding(12)
            .background(Color(.tertiarySystemGroupedBackground))
            .cornerRadius(10)

            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text("4 位安全配对码")
                        .font(.caption)
                        .foregroundColor(.secondary)
                    Text(server.pinCode)
                        .font(.system(size: 30, weight: .bold, design: .monospaced))
                        .foregroundColor(.blue)
                        .tracking(6)
                }
                Spacer()
                Button("换一个") {
                    server.regeneratePin()
                }
                .buttonStyle(.bordered)
            }
            .padding(12)
            .background(Color(.tertiarySystemGroupedBackground))
            .cornerRadius(10)

            Text("同一 Wi-Fi 下电脑端会自动发现本机；若未自动出现，请在电脑输入上方 IP 与配对码。")
                .font(.caption2)
                .foregroundColor(.secondary)
        }
        .padding()
        .background(Color(.secondarySystemGroupedBackground))
        .cornerRadius(14)
    }

    private var controlsCard: some View {
        VStack(spacing: 12) {
            Toggle(isOn: $keepAwake) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("传输时保持屏幕常亮")
                        .font(.subheadline)
                    Text("防止锁屏后 iOS 中断 Wi-Fi 传输")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }
            }

            if server.isRunning {
                Button {
                    oledDimMode = true
                } label: {
                    Label("进入 OLED 省电黑屏模式（保持后台满速）", systemImage: "moon.fill")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
            }
        }
        .padding()
        .background(Color(.secondarySystemGroupedBackground))
        .cornerRadius(14)
    }

    private var logsCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("实时同步日志")
                .font(.subheadline)
                .fontWeight(.semibold)
                .foregroundColor(.secondary)

            if server.recentLogs.isEmpty {
                Text("暂无操作记录")
                    .font(.caption)
                    .foregroundColor(.secondary)
            } else {
                ForEach(server.recentLogs.prefix(8), id: \.self) { line in
                    Text(line)
                        .font(.system(.caption, design: .monospaced))
                        .foregroundColor(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .padding()
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(.secondarySystemGroupedBackground))
        .cornerRadius(14)
    }
}
