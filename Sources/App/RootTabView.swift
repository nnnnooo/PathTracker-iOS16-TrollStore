import SwiftUI
import UIKit

enum RootTab: Int, Hashable {
    case today = 0
    case world = 1
    case chinaMap = 2
    case trips = 3
    case stats = 4
}

@MainActor
final class RootModalRouter: ObservableObject {
    static let shared = RootModalRouter()

    enum ModalKind {
        case settings
        case stay(Stay, showsDayLink: Bool)
    }

    struct PresentedModal: Identifiable {
        let id = UUID()
        let kind: ModalKind
    }

    @Published var presented: PresentedModal?
    @Published var wantsYearReport = false
    var pendingModalAfterDismiss: ModalKind?

    func presentSettings() {
        if case .settings = presented?.kind { return }
        if presented != nil {
            pendingModalAfterDismiss = .settings
            presented = nil
        } else {
            presented = PresentedModal(kind: .settings)
        }
    }

    func dismissSettings() {
        if case .settings = presented?.kind {
            presented = nil
        }
    }

    func presentStay(_ stay: Stay, showsDayLink: Bool = false) {
        if presented != nil {
            pendingModalAfterDismiss = .stay(stay, showsDayLink: showsDayLink)
            presented = nil
        } else {
            presented = PresentedModal(kind: .stay(stay, showsDayLink: showsDayLink))
        }
    }
}

struct RootTabView: View {
    @EnvironmentObject private var store: DataStore
    @ObservedObject private var modalRouter = RootModalRouter.shared
    @State private var selectedTab: RootTab = .today
    @State private var tripsReplayToken = 0

    init() {
        let appearance = UITabBarAppearance()
        appearance.configureWithDefaultBackground()
        appearance.backgroundEffect = UIBlurEffect(style: .systemUltraThinMaterial)
        appearance.backgroundColor = .clear
        UITabBar.appearance().standardAppearance = appearance
        UITabBar.appearance().scrollEdgeAppearance = appearance
    }

    private var settingsBinding: Binding<Bool> {
        Binding(
            get: {
                if case .settings = modalRouter.presented?.kind { return true }
                return false
            },
            set: { show in
                if show {
                    modalRouter.presentSettings()
                } else {
                    modalRouter.dismissSettings()
                }
            }
        )
    }

    private func tabDisplayName(_ tab: RootTab) -> String {
        switch tab {
        case .today: return "今天"
        case .world: return "足迹"
        case .chinaMap: return "地图"
        case .trips: return "旅程"
        case .stats: return "统计"
        }
    }

    var body: some View {
        TabView(selection: $selectedTab) {
            TodayView(showingSettings: settingsBinding, isTabActive: selectedTab == .today)
                .tabItem {
                    Label("今天", systemImage: "point.topleft.down.curvedto.point.filled.bottomright.up")
                }
                .tag(RootTab.today)

            WorldView(showingSettings: settingsBinding, selectedTab: $selectedTab)
                .tabItem {
                    Label("足迹", systemImage: "globe.asia.australia.fill")
                }
                .tag(RootTab.world)

            UnifiedMapTabView(showingSettings: settingsBinding)
                .tabItem {
                    Label("地图", systemImage: "map.fill")
                }
                .tag(RootTab.chinaMap)

            TripsView(showingSettings: settingsBinding, replayToken: tripsReplayToken)
                .tabItem {
                    Label("旅程", systemImage: "suitcase.fill")
                }
                .tag(RootTab.trips)

            StatsView(showingSettings: settingsBinding)
                .tabItem {
                    Label("统计", systemImage: "chart.bar.xaxis")
                }
                .tag(RootTab.stats)
        }
        .onAppear {
            let name = tabDisplayName(selectedTab)
            CrashBlackbox.shared.setCurrentPage(name)
            #if DEBUG
            DebugPerfMonitor.shared.setTab(name)
            #endif
        }
        .onChange(of: selectedTab) { newTab in
            Haptics.selection()
            let name = tabDisplayName(newTab)
            CrashBlackbox.shared.setCurrentPage(name)
            #if DEBUG
            DebugPerfMonitor.shared.setTab(name)
            #endif
            if newTab == .trips {
                tripsReplayToken &+= 1
            }
        }
        .onOpenURL { url in
            handleDeepLink(url)
        }
        .sheet(item: $modalRouter.presented, onDismiss: {
            modalRouter.presented = nil
            if let pending = modalRouter.pendingModalAfterDismiss {
                modalRouter.pendingModalAfterDismiss = nil
                // 等待 UIKit 呈现栈真正空闲后再弹出下一层 Sheet，避免 iOS 16 吞弹窗或锁死过渡层
                PresentationScheduler.whenReady {
                    if modalRouter.presented == nil {
                        modalRouter.presented = RootModalRouter.PresentedModal(kind: pending)
                    }
                }
            }
        }) { item in
            switch item.kind {
            case .settings:
                SettingsView()
            case .stay(let stay, let showsDayLink):
                StayDetailSheet(stay: stay, showsDayLink: showsDayLink)
            }
        }
    }

    private func handleDeepLink(_ url: URL) {
        let scheme = url.scheme?.lowercased() ?? ""
        let host = url.host?.lowercased() ?? ""
        guard scheme == "waytrace16" || scheme == "waytrace16test" || scheme == "waytrace" else { return }
        if host == "year" {
            modalRouter.presented = nil
            selectedTab = .stats
            modalRouter.wantsYearReport = true
            return
        }
        guard host == "stay",
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let idString = components.queryItems?.first(where: { $0.name == "id" })?.value,
              let stayID = UUID(uuidString: idString),
              let stay = store.stays.first(where: { $0.id == stayID }) else { return }
        selectedTab = .today
        modalRouter.presentStay(stay)
    }
}
