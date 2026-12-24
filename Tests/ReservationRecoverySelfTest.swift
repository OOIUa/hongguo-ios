// SPDX-License-Identifier: GPL-3.0-only
import Foundation

@main
struct ReservationRecoverySelfTest {
    static func main() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let disk = ReservationDisk(url: folder.appendingPathComponent("local.json"))
        defer { try? FileManager.default.removeItem(at: folder) }
        let empty = try disk.read()
        precondition(empty.isEmpty)
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let drama = Drama(id: "101", title: "测试系列", coverURL: "", summary: "", episodeCount: 0)
        var item = DeviceReservation(drama: drama, text: "预计明日上线")
        precondition(item.needsCheck(at: now))
        item.checkedAt = now
        precondition(!item.needsCheck(at: now.addingTimeInterval(14_399)))
        precondition(item.needsCheck(at: now.addingTimeInterval(14_400)))
        item.checkFailed = true
        precondition(!item.needsCheck(at: now.addingTimeInterval(299)))
        precondition(item.needsCheck(at: now.addingTimeInterval(300)))
        item.checkFailed = false

        func feed(_ cards: [[String:Any]]) -> [String:Any] {
            ["search_tabs": [["data": [["subscribe_items": cards]]]]]
        }
        let other: [String:Any] = ["item_id":"102","title":"测试系列","series_id":"999","sub_info":"已上线"]
        let card: [String:Any] = ["item_id_str":"101","schedule_publish_time":1_700_000_600,
                                  "video_data":["series_id_str":"201"]]
        precondition(item.applySchedule(feed([other])))
        precondition(item.drama.id == "101" && item.publishText == "预计明日上线")
        precondition(!item.applySchedule(feed([card, ["item_id":101,"series_id":"301"]])))
        precondition(item.drama.id == "101")
        precondition(item.applySchedule(feed([card,other])))
        precondition(item.publishAt == 1_700_000_600_000 && item.publishText.isEmpty && item.drama.id == "201")
        precondition(item.needsCheck(at: now.addingTimeInterval(600)))
        precondition(item.applySchedule(feed([other])) && item.drama.id == "201")
        func episodes(_ id: String, _ rows: [[String:Any]]) -> [String:Any] {
            ["201":["video_data":["series_id":id,"video_list":rows]]]
        }
        let episode: [String:Any] = ["vid_index":1, "vid":"801", "title":"第1集"]
        item.applyCatalogue(["201": ["video_data": ["series_id": "201", "content_type": 1003, "video_list": [episode]]]])
        precondition(!item.online)
        item.applyCatalogue(episodes("101", [episode]))
        precondition(!item.online)
        item.applyCatalogue(episodes("201", [["vid":"901", "vid_index":0],["vid":"902","vid_index":1,"title":"预告片"]]))
        item.applyCatalogue(episodes("201", [["vid":"99", "vid_index":true],["vid":true,"vid_index":1]]))
        precondition(!item.online)
        item.applyCatalogue(episodes("201", [["vid":"802","vid_index":2], episode]))
        precondition(item.online && item.drama.firstEpisodeVID == "801" && item.drama.episodeCount == 2)
        precondition(!item.needsCheck(at: now.addingTimeInterval(500_000)))

        let alias = DeviceReservation(drama: item.drama, text: "")
        var second = DeviceReservation(drama: Drama(id: "103", title: "测试系列", coverURL: "", summary: "", episodeCount: 0), text: "")
        second.drama = item.drama
        let coalesced = DeviceReservation.coalesced([alias, item, second])
        precondition(coalesced.count == 1 && coalesced[0].online && coalesced[0].identifiers == Set(["101","103","201"]))
        try disk.write(coalesced)
        let stored = try disk.read()
        precondition(stored.first?.token == item.token && stored.first?.online == true)
        let cloud = CloudReservation(drama: Drama(id:"reservation:103", title:"云预约", coverURL:"", summary:"", episodeCount:0),
                                     online:false, publishText:"待上线", itemID:"103")
        let rows = ReservationListing.merge(stored, cloud: [cloud])
        precondition(rows.count == 1 && rows[0].item.canOpen && rows[0].cloud?.id == "reservation:103" && rows[0].local?.id == "101")
        precondition(ReservationListing.merge([], cloud: [cloud]).first?.item.id == cloud.id)
        precondition(ReservationListing.merge(stored, cloud: []).first?.item.id == "201")
        let released = CloudReservation(drama: Drama(id:"301", title:"云预约", coverURL:"", summary:"", episodeCount:5),
                                        online:true, publishText:"已上线", itemID:"104")
        let placeholder = CloudReservation(drama: cloud.drama, online:true, publishText:"已上线", itemID:"103")
        precondition(ReservationListing.playable([], cloud: [cloud, placeholder], owner: "first").isEmpty)
        precondition(ReservationListing.playable(stored, cloud: [cloud, released], owner: "first").map(\.id) == ["201", "301"])
        precondition(ReservationListing.playable(stored, cloud: [released], owner: nil).map(\.id) == ["201"])
        precondition(ReservationListing.playable([], cloud: [released], owner: "").isEmpty)
        precondition(ReservationListing.playable([], cloud: [], owner: "second").isEmpty)
        let pending = DeviceReservation(drama: Drama(id:"104", title:"待上线", coverURL:"", summary:"", episodeCount:0), text:"")
        precondition(ReservationListing.playable([pending], cloud: [released], owner: nil).isEmpty)
        precondition(ReservationListing.playable([pending], cloud: [released], owner: "first").map(\.id) == ["301"])
        print("PASS reservation overview, verified cloud visibility, playable IDs and local/cloud aliases")
        try Data("invalid".utf8).write(to: disk.url)
        do { _ = try disk.read(); fatalError("Malformed local reservation data must not be discarded") } catch {}
        let intact = try Data(contentsOf: disk.url)
        precondition(intact == Data("invalid".utf8))

        let domain = "test.progress." + UUID().uuidString
        let defaults = UserDefaults(suiteName: domain)!
        defer { defaults.removePersistentDomain(forName: domain) }
        defaults.set(true, forKey: "account.progressUploadsEnabled")
        let prefs = ProgressUploadPreference(defaults: defaults)
        precondition(prefs.restore(savedOwner: "first"))
        precondition(!prefs.restore(savedOwner: "second"))
        prefs.set(true, for: "second")
        prefs.set(false, for: "first")
        precondition(!prefs.enabled(for: "first") && prefs.enabled(for: "second"))
        prefs.set(true, for: "")
        precondition(!prefs.enabled(for: ""))
        defaults.set(true, forKey: "account.progressUploadsEnabled")
        precondition(!prefs.restore(savedOwner: nil) && !prefs.restore(savedOwner: "third"))
        precondition(AccountRecovery.canRetryAfterReconnect(URLError(.notConnectedToInternet)))
        precondition(AccountRecovery.canRetryAfterReconnect(URLError(.timedOut)))
        precondition(!AccountRecovery.canRetryAfterReconnect(URLError(.cancelled)))
        precondition(!AccountRecovery.canRetryAfterReconnect(HGError.message("账号失效")))
        print("Local reservations, account-scoped sync and recovery checks passed")
    }
}
