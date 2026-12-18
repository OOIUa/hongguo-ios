// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import Combine
import UserNotifications

@MainActor
final class LocalReservations: NSObject, ObservableObject {
    static let shared = LocalReservations()
    private static let reminderKey = "deviceReservations.reminders"
    private let disk = ReservationDisk(url: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Hongguo/device-reservations.json"))
    @Published private(set) var entries: [DeviceReservation] = []
    @Published private(set) var readFailed = false
    @Published private(set) var refreshing = false
    @Published private(set) var remindersEnabled = UserDefaults.standard.bool(forKey: LocalReservations.reminderKey)
    @Published private(set) var requestingPermission = false
    @Published var message: String?
    @Published var showReservations = false
    private var checkAgain = false
    private var manualPending = false

    private override init() {
        super.init()
        reload()
    }

    func reload() {
        do {
            entries = try disk.read()
            readFailed = false
            message = nil
        } catch {
            readFailed = true
            message = "暂时无法读取本机预约，原记录已保留。请在「我的预约」重试。"
        }
    }

    private func commit(_ next: [DeviceReservation]) -> Bool {
        guard !readFailed else { return false }
        do {
            try disk.write(next)
            entries = next
            return true
        } catch {
            message = "本机预约保存失败，请检查可用空间后重试。"
            return false
        }
    }

    func contains(_ id: String) -> Bool { entries.contains { $0.identifiers.contains(id) } }

    func add(_ work: RelatedWork) {
        guard work.upcoming, ProtocolJSON.identifier(work.id) != nil, !contains(work.id) else { return }
        message = nil
        let item = DeviceReservation(drama: work.drama, text: work.releaseText)
        guard commit([item] + entries) else { return }
        Task { await refresh() }
    }

    func remove(_ drama: Drama) {
        let removed = entries.filter { $0.identifiers.contains(drama.id) }
        guard !removed.isEmpty, commit(entries.filter { !$0.identifiers.contains(drama.id) }) else { return }
        cancelReminders(for: removed)
        message = nil
    }

    func setReminders(_ enabled: Bool) async {
        guard !requestingPermission else { return }
        message = nil
        if enabled {
            requestingPermission = true
            defer { requestingPermission = false }
            do {
                guard try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) else {
                    message = "请在系统设置中允许红果发送通知。"
                    return
                }
            } catch { message = "未能开启通知，请稍后重试。"; return }
        } else {
            cancelReminders(for: entries)
        }
        remindersEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: Self.reminderKey)
    }

    private func cancelReminders(for records: [DeviceReservation]) {
        let ids = records.map { "reservation.\($0.token.uuidString)" }
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: ids)
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: ids)
    }

    private func notify(_ item: DeviceReservation) async {
        guard remindersEnabled, entries.contains(where: { $0.token == item.token && $0.online }) else { return }
        let content = UNMutableNotificationContent()
        content.title = "预约的新剧已上线"
        content.body = "《\(item.drama.title)》已有正片，点此查看我的预约。"
        content.sound = .default
        let request = UNNotificationRequest(identifier: "reservation.\(item.token.uuidString)", content: content, trigger: nil)
        do { try await UNUserNotificationCenter.current().add(request) }
        catch { message = "新剧已上线，未能发送提醒。请检查系统通知权限。" }
        if !remindersEnabled || !entries.contains(where: { $0.token == item.token }) { cancelReminders(for: [item]) }
    }

    func refresh(manual: Bool = false) async {
        if readFailed { reload() }
        guard !readFailed else { return }
        if refreshing {
            checkAgain = true
            manualPending = manualPending || manual
            return
        }
        refreshing = true
        defer {
            refreshing = false
            if checkAgain {
                let force = manualPending
                checkAgain = false
                manualPending = false
                Task { await refresh(manual: force) }
            }
        }
        if remindersEnabled {
            let permission = await UNUserNotificationCenter.current().notificationSettings()
            if permission.authorizationStatus == .denied {
                await setReminders(false)
                message = "系统通知已关闭，开启权限后可重新设置上线提醒。"
            }
        }
        let now = Date()
        let pending = entries.filter { !$0.online && (manual || $0.needsCheck(at: now)) }
            .sorted { ($0.checkedAt ?? .distantPast) < ($1.checkedAt ?? .distantPast) }
        if manual { message = nil }
        var failures = 0
        // Query at most twelve stale records per foreground visit. A pull-to-refresh checks every pending record.
        for item in pending.prefix(manual ? pending.count : 12) {
            guard !Task.isCancelled else { break }
            let checked = await DramaAPI.shared.checkDeviceReservation(item)
            // A cancellation or a remove/re-add while the request was in flight invalidates this result.
            guard !Task.isCancelled, let index = entries.firstIndex(where: { $0.token == checked.token }) else { continue }
            let firstRelease = checked.online && !entries.contains { $0.online && $0.drama.id == checked.drama.id }
            var next = entries
            next[index] = checked
            guard commit(DeviceReservation.coalesced(next)) else { return }
            if checked.checkFailed { failures += 1 }
            if firstRelease { await notify(checked) }
        }
        if manual && failures > 0 { message = "有 \(failures) 部作品未能更新，已保留原有排期。" }
    }
}

extension LocalReservations: UNUserNotificationCenterDelegate {
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                            withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .sound, .list])
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                            withCompletionHandler completionHandler: @escaping () -> Void) {
        if response.notification.request.identifier.hasPrefix("reservation.") {
            Task { @MainActor in self.showReservations = true }
        }
        completionHandler()
    }
}
