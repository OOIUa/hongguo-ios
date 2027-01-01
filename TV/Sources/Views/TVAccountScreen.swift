// SPDX-License-Identifier: GPL-3.0-only
import SwiftUI
import UIKit

@MainActor
struct TVAccountScreen: View {
    @ObservedObject private var account = AccountService.shared
    @Environment(\.scenePhase) private var scene
    @State private var confirmLogout = false
    @State private var confirmReset = false
    @State private var login: WebLogin?
    @State private var polling: Task<Void, Never>?
    @State private var displayed: DisplayedQR?
    @State private var scanned = false
    @State private var scanMessage: String?

    private struct DisplayedQR {
        let id = UUID()
        let image: UIImage
        let deadline: Date
        let expiry: WebLoginRules.QRExpiry
        let number: Int
        static let limit = 3

        var durationLabel: String {
            guard let seconds = expiry.reportedSeconds else { return "未返回有效期，预计可用 \(expiry.lifetime) 秒" }
            if seconds > expiry.lifetime { return "本次最多显示 \(expiry.lifetime) 秒" }
            return expiry.clock == .device ? "本码预计可用 \(seconds) 秒" : "本码有效期 \(seconds) 秒"
        }
    }

    var body: some View {
        ZStack {
            Backdrop()
            HStack(spacing: 120) {
                identity
                    .frame(width: 540)
                VStack(alignment: .leading, spacing: 30) {
                    Text(account.authenticated ? "我的红果账号" : "红果账号")
                        .font(.system(size: 56, weight: .heavy))
                    HStack(spacing: 18) {
                        if account.busy || (login != nil && displayed == nil) { ProgressView() }
                        Text(scanMessage ?? account.state)
                            .font(.system(size: 29, weight: .semibold)).foregroundStyle(Palette.peach)
                    }
                    if let message = account.message, login == nil {
                        Text(message).foregroundStyle(Palette.secondary).lineLimit(3)
                    }
                    controls
                }
                .font(.system(size: 27))
                .frame(maxWidth: 790, alignment: .leading)
                .buttonStyle(TVButtonStyle())
                .toggleStyle(TVSwitchStyle())
                .focusSection()
            }
            .padding(.horizontal, 60)
        }
        .onDisappear { cancelLogin() }
        .onChange(of: scene) { _, phase in
            if phase != .active { cancelLogin() }
        }
        .onChange(of: account.hasCredentials) { _, saved in
            if saved { cancelLogin() }
        }
        .alert("在这台 Apple TV 上退出账号？", isPresented: $confirmLogout) {
            Button("取消", role: .cancel) {}
            Button("退出登录", role: .destructive) { account.logout() }
        } message: {
            Text("将清除本机的登录资料和待上传进度。已同步到红果的记录会保留。")
        }
        .alert("清除本机登录资料？", isPresented: $confirmReset) {
            Button("取消", role: .cancel) {}
            Button("清除资料", role: .destructive) { account.clearUnreadableAccount() }
        } message: {
            Text("将移除这台 Apple TV 上无法读取的账号资料，需要重新扫码登录。")
        }
    }

    @ViewBuilder private var identity: some View {
        if let code = displayed, scene == .active {
            VStack(spacing: 22) {
                Image(uiImage: code.image)
                    .interpolation(.none).resizable().scaledToFit()
                    .frame(width: 400, height: 400).padding(40)
                    .background(.white, in: RoundedRectangle(cornerRadius: 28))
                    .accessibilityLabel("红果账号登录二维码")
                HStack {
                    Text(code.durationLabel)
                    Text("· 剩余")
                    Text(code.deadline, style: .timer).monospacedDigit().fixedSize()
                }.font(.system(size: 26))
                if !scanned {
                    Text(code.number < DisplayedQR.limit
                         ? "未扫码时，到期自动换新码（还可换 \(DisplayedQR.limit - code.number) 次）"
                         : "本次到期后，可手动刷新二维码")
                    .font(.system(size: 24)).foregroundStyle(Palette.secondary)
                }
            }
            // A stalled status check must not keep a stale code on screen.
            .task(id: code.id) {
                try? await Task.sleep(for: .seconds(max(0, code.deadline.timeIntervalSinceNow)))
                guard !Task.isCancelled else { return }
                expire(code)
            }
        } else {
            VStack(spacing: 30) {
                Image(systemName: account.authenticated ? "person.crop.circle.fill" : "person.crop.circle")
                    .font(.system(size: 150)).foregroundStyle(Palette.peach)
                if account.authenticated {
                    Text(account.nickname.isEmpty ? "红果用户" : account.nickname)
                        .font(.title2.bold()).lineLimit(1)
                    Text("已读取 \(account.favorites.count) 部收藏 · \(account.history.count) 条历史")
                        .font(.system(size: 26)).foregroundStyle(Palette.secondary)
                }
            }
        }
    }

    @ViewBuilder private var controls: some View {
        if account.localReadFailed {
            Button("重新读取本机账号") { Task { await account.retrySavedAccount() } }
                .disabled(account.busy)
            Button("清除资料并重新登录", role: .destructive) { confirmReset = true }
                .disabled(account.busy)
        } else if account.hasCredentials {
            if account.authenticated {
                Toggle("同步此后观看进度", isOn: $account.progressUploadsEnabled)
                Text("首次登录默认关闭。开启后，这台 Apple TV 会将之后的观看进度上传到当前红果账号。关闭后将清空待上传记录。")
                    .foregroundStyle(Palette.secondary).fixedSize(horizontal: false, vertical: true)
                if let error = account.progressUploadError {
                    Text(error).foregroundStyle(Palette.peach).lineLimit(2)
                    if account.pendingProgressCount > 0 {
                        Button("重试上传") { account.flushPendingUploads() }.disabled(account.busy)
                    }
                }
                if let error = account.listErrors.first {
                    Text(error).foregroundStyle(Palette.peach).lineLimit(2)
                } else if let sync = account.lastSyncAt {
                    Text("上次刷新  \(sync.formatted(date: .abbreviated, time: .shortened))")
                        .foregroundStyle(Palette.secondary)
                }
                Button("刷新账号数据") { Task { await account.refresh(reloadFavoriteCounts: true) } }
                    .disabled(account.busy)
            } else {
                Button("重新验证账号") { Task { await account.verify() } }.disabled(account.busy)
            }
            Button("退出登录", role: .destructive) { confirmLogout = true }
        } else {
            Text("请用手机上的红果 App 扫码，在手机上确认登录。登录后，使用这台 Apple TV 的人都能查看账号片单和观看记录。")
                .fixedSize(horizontal: false, vertical: true).foregroundStyle(Palette.secondary)
            HStack(spacing: 32) {
                Button(login == nil ? "获取登录二维码" : "刷新二维码") { startLogin() }
                    .buttonStyle(TVButtonStyle(selected: true))
                    .disabled(scene != .active || account.busy || (login != nil && displayed == nil))
                if login != nil { Button("取消扫码") { cancelLogin() } }
            }
        }
    }

    private func cancelLogin() {
        polling?.cancel()
        polling = nil
        login?.cancel()
        login = nil
        displayed = nil
        scanned = false
        scanMessage = nil
    }

    private func expire(_ code: DisplayedQR, serverReported: Bool = false) {
        guard displayed?.id == code.id else { return }
        #if DEBUG
        print("[HongguoTV][QR] expired source=\(serverReported ? "server" : "deadline") code=\(code.number)")
        #endif
        let renew = !scanned && code.number < DisplayedQR.limit
        cancelLogin()
        if renew {
            startLogin(number: code.number + 1)
        } else {
            scanMessage = "二维码已过期，请重新获取。"
        }
    }

    private func startLogin(number: Int = 1) {
        guard scene == .active, !account.busy, !account.hasCredentials, !account.localReadFailed else { return }
        cancelLogin()
        account.clearMessage()
        let session = WebLogin()
        login = session
        scanMessage = number == 1 ? "正在获取二维码…" : "上个二维码已到期，正在获取新码…"
        polling = Task { @MainActor in
            do {
                let qr = try await session.qr()
                try Task.checkCancellation()
                guard login === session, scene == .active else { return }
                #if DEBUG
                print("[HongguoTV][QR] clock=\(qr.expiry.clock.rawValue) reportedSeconds=\(qr.expiry.reportedSeconds ?? -1) limitSeconds=\(qr.lifetime) code=\(number)")
                #endif
                guard qr.deadline > Date(), let image = UIImage(data: qr.image) else {
                    throw HGError.message("二维码不可用，请重新获取。")
                }
                let code = DisplayedQR(image: image, deadline: qr.deadline, expiry: qr.expiry, number: number)
                displayed = code
                scanMessage = number == 1 ? "等待手机扫码确认" : "已更换新码，请扫描当前二维码"
                while true {
                    try await Task.sleep(for: .seconds(2))
                    guard login === session, displayed?.id == code.id else { return }
                    guard Date() < code.deadline else { expire(code); return }
                    let status = try await session.pollStatus {
                        guard !Task.isCancelled, login === session else { return }
                        // The website accepted the confirmation. Let the same-origin redirect finish
                        // without a countdown task replacing this session during the request.
                        displayed = nil
                        scanMessage = "正在验证登录…"
                    }
                    try Task.checkCancellation()
                    guard login === session, scene == .active else { return }
                    switch status {
                    case .waiting: continue
                    case .scanned:
                        scanned = true
                        scanMessage = "已扫码，请在手机上确认登录"
                        continue
                    case .expired:
                        expire(code, serverReported: true)
                        return
                    case .refused:
                        throw HGError.message("手机已取消登录。")
                    case .confirmed: break
                    }
                    let cookie = try await session.credentials()
                    try Task.checkCancellation()
                    guard login === session else { return }
                    // From here the shared account service owns verification and persistence.
                    polling = nil
                    cancelLogin()
                    guard scene == .active, !account.hasCredentials else { return }
                    await account.importCookie(cookie)
                    return
                }
            } catch {
                guard !Task.isCancelled, login === session else { return }
                cancelLogin()
                scanMessage = error is HGError || error is WebLoginFailure
                    ? error.localizedDescription : "扫码登录未完成，请检查网络后重试。"
            }
        }
    }
}
