import SwiftUI
import UIKit

enum RootTab: Int, Hashable {
    case today = 0
    case world = 1
    case chinaMap = 2
    case trips = 3
    case stats = 4
}

struct RootTabView: View {
    @EnvironmentObject private var store: DataStore
    @State private var selectedTab: RootTab = .today
    @State private var tripsReplayToken = 0
    @State private var showingSettings = false
    @State private var activeSheet: ActiveSheet?

    private enum ActiveSheet: Identifiable {
        case settings
        case stay(Stay)

        var id: String {
            switch self {
            case .settings: return "settings"
            case .stay(let stay): return "stay-\(stay.id.uuidString)"
            }
        }
    }

    var body: some View {
        TabView(selection: $selectedTab) {
            TodayView(showingSettings: $showingSettings)
                .tabItem {
                    Label("今天", systemImage: "point.topleft.down.curvedto.point.filled.bottomright.up")
                }
                .tag(RootTab.today)

            WorldView(showingSettings: $showingSettings, selectedTab: $selectedTab)
                .tabItem {
                    Label("足迹", systemImage: "globe.asia.australia.fill")
                }
                .tag(RootTab.world)

            ChinaLightUpTabView(showingSettings: $showingSettings)
                .tabItem {
                    Label("省市县", systemImage: "map.fill")
                }
                .tag(RootTab.chinaMap)

            TripsView(showingSettings: $showingSettings, replayToken: tripsReplayToken)
                .tabItem {
                    Label("旅程", systemImage: "suitcase.fill")
                }
                .tag(RootTab.trips)

            StatsView(showingSettings: $showingSettings)
                .tabItem {
                    Label("统计", systemImage: "chart.bar.xaxis")
                }
                .tag(RootTab.stats)
        }
        .onChange(of: selectedTab) { newTab in
            Haptics.selection()
            if newTab == .trips {
                tripsReplayToken &+= 1
            }
        }
        .onChange(of: showingSettings) { show in
            if show {
                activeSheet = .settings
            } else if case .settings = activeSheet {
                activeSheet = nil
            }
        }
        .onOpenURL { url in
            handleDeepLink(url)
        }
        .sheet(item: $activeSheet, onDismiss: {
            showingSettings = false
        }) { sheet in
            switch sheet {
            case .settings:
                SettingsView()
            case .stay(let stay):
                StayDetailSheet(stay: stay)
            }
        }
    }

    private func handleDeepLink(_ url: URL) {
        guard url.scheme?.lowercased() == "waytrace16",
              url.host?.lowercased() == "stay",
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let idString = components.queryItems?.first(where: { $0.name == "id" })?.value,
              let stayID = UUID(uuidString: idString),
              let stay = store.stays.first(where: { $0.id == stayID }) else { return }
        selectedTab = .today
        showingSettings = false
        activeSheet = .stay(stay)
    }
}
