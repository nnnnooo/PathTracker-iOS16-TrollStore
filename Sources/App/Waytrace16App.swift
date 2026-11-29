import SwiftUI
import Combine
import Photos
import UserNotifications
import UIKit

@main
struct Waytrace16App: App {
    @Environment(\.scenePhase) private var scenePhase

    @StateObject private var store: DataStore
    @StateObject private var tagger: PlaceTagger
    @StateObject private var engine: LocationEngine
    @StateObject private var chinaStore = ChinaRegionsStore.shared

    init() {
        let store = DataStore()
        let tagger = PlaceTagger(store: store)
        let engine = LocationEngine(store: store, tagger: tagger)
        _store = StateObject(wrappedValue: store)
        _tagger = StateObject(wrappedValue: tagger)
        _engine = StateObject(wrappedValue: engine)
    }

    var body: some Scene {
        WindowGroup {
            RootTabView()
                .environmentObject(store)
                .environmentObject(tagger)
                .environmentObject(engine)
                .environmentObject(chinaStore)
                .onReceive(NotificationCenter.default.publisher(for: UIApplication.didReceiveMemoryWarningNotification)) { _ in
                    ChinaGeoLoader.releaseMemoryCaches()
                    Task { await StintPhotoFetcher.shared.invalidateCaches() }
                }
                .onAppear {
                    tagger.enqueue()
                    Task {
                        await requestInitialPermissionsIfNeeded()
                        await PhotoFootprints.importNewPhotosIfEnabled(into: store, tagger: tagger)
                    }
                }
        }
        .onChange(of: scenePhase) { phase in
            switch phase {
            case .active:
                engine.refreshState()
                tagger.enqueue()
                Task {
                    await PhotoFootprints.importNewPhotosIfEnabled(into: store, tagger: tagger)
                }
            case .background:
                engine.persistNow()
                ChinaGeoLoader.releaseMemoryCaches()
                Task { await StintPhotoFetcher.shared.invalidateCaches() }
            default:
                break
            }
        }
    }

    @MainActor
    private func requestInitialPermissionsIfNeeded() async {
        let key = "wt16.didRequestStartupPermissions"
        guard !UserDefaults.standard.bool(forKey: key) else { return }
        UserDefaults.standard.set(true, forKey: key)

        // 稍微延迟等待首屏稳定，避免与系统的运动与健身弹窗抢焦点
        try? await Task.sleep(nanoseconds: 600_000_000)

        // 1. 申请通知权限
        let center = UNUserNotificationCenter.current()
        let notifSettings = await center.notificationSettings()
        if notifSettings.authorizationStatus == .notDetermined {
            _ = try? await center.requestAuthorization(options: [.alert, .sound, .badge])
        }

        // 2. 申请照片权限
        if PHPhotoLibrary.authorizationStatus(for: .readWrite) == .notDetermined {
            _ = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        }
    }
}
