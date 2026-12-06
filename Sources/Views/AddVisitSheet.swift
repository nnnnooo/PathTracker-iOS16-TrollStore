import SwiftUI
import MapKit
import CoreLocation

/// A visit added manually: somewhere you've been that wasn't recorded by GPS.
enum ManualVisit {
    static let source = "manual"

    /// Creates a 1-hour midday stay on `day` in the place's own time zone.
    @MainActor
    @discardableResult
    static func add(
        name: String?,
        at mapCoordinate: CLLocationCoordinate2D,
        timeZone: TimeZone?,
        on day: Date,
        in store: DataStore
    ) -> Stay {
        let gps = ChinaCoordinates.gpsCoordinate(for: mapCoordinate)
        let arrival = midday(of: day, in: timeZone)
        var stay = Stay(
            arrival: arrival,
            departure: arrival.addingTimeInterval(3_600),
            coordinate: gps,
            sampleCount: 1,
            sourceRaw: source
        )
        stay.customName = name?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        stay.timeZoneID = timeZone?.identifier
        store.upsertStay(stay)
        return stay
    }

    /// Noon on the chosen calendar day in the destination's time zone.
    static func midday(of day: Date, in zone: TimeZone?) -> Date {
        var parts = Calendar.current.dateComponents([.year, .month, .day], from: day)
        parts.hour = 12
        var there = Calendar(identifier: .gregorian)
        there.timeZone = zone ?? .current
        return there.date(from: parts) ?? day
    }
}

/// iOS 16 compatible MKLocalSearchCompleter wrapper for AddVisitSheet.
@MainActor
final class PlaceSearchCompleter: NSObject, ObservableObject, MKLocalSearchCompleterDelegate {
    @Published private(set) var results: [MKLocalSearchCompletion] = []
    @Published private(set) var isDone = false

    private let completer = MKLocalSearchCompleter()

    override init() {
        super.init()
        completer.delegate = self
        completer.resultTypes = [.address, .pointOfInterest, .query]
    }

    func search(_ query: String) {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            completer.cancel()
            results = []
            isDone = false
            return
        }
        isDone = false
        completer.queryFragment = trimmed
    }

    nonisolated func completerDidUpdateResults(_ completer: MKLocalSearchCompleter) {
        let items = completer.results
        Task { @MainActor in
            self.results = items
            self.isDone = true
        }
    }

    nonisolated func completer(_ completer: MKLocalSearchCompleter, didFailWithError error: Error) {
        Task { @MainActor in
            self.results = []
            self.isDone = true
        }
    }
}

/// Search for a city, sight, or place and pick a date to record a manual visit
/// that lights up its city, province, country, and passport stamps.
struct AddVisitSheet: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var store: DataStore
    @EnvironmentObject private var tagger: PlaceTagger

    @StateObject private var completer = PlaceSearchCompleter()
    @State private var query = ""
    @State private var resolving: MKLocalSearchCompletion?
    @State private var failed = false
    @State private var pickedItem: MKMapItem?
    @State private var showDateStep = false
    @State private var day = Date()

    var body: some View {
        NavigationStack {
            Group {
                if showDateStep, let item = pickedItem {
                    confirmStep(for: item)
                } else {
                    searchStep
                }
            }
            .navigationTitle("添加去过的地方")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    if showDateStep {
                        Button("重选地点") {
                            showDateStep = false
                            pickedItem = nil
                        }
                    } else {
                        Button("关闭") { dismiss() }
                    }
                }
            }
            .alert("没能找到这个地方", isPresented: $failed) {
                Button("好的", role: .cancel) {}
            } message: {
                Text("检查一下网络，或者换个名字再试。")
            }
        }
    }

    private var searchStep: some View {
        List {
            ForEach(completer.results, id: \.self) { result in
                Button {
                    pick(result)
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "mappin.circle.fill")
                            .font(.title2)
                            .foregroundColor(.indigo)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(result.title)
                                .foregroundColor(.primary)
                            if !result.subtitle.isEmpty {
                                Text(result.subtitle)
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                                    .lineLimit(1)
                            }
                        }
                        Spacer(minLength: 0)
                        if resolving == result {
                            ProgressView()
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(resolving != nil)
            }
        }
        .listStyle(.plain)
        .overlay {
            if query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "mappin.and.ellipse")
                        .font(.system(size: 40))
                        .foregroundColor(.secondary.opacity(0.6))
                    Text("去过哪儿？")
                        .font(.headline)
                    Text("搜索城市、景点或地名，选好日期即可点亮对应省市和护照。")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 36)
                }
            } else if completer.results.isEmpty && completer.isDone {
                VStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 36))
                        .foregroundColor(.secondary.opacity(0.6))
                    Text("未找到“\(query)”")
                        .font(.headline)
                    Text("试试换个关键词或加上城市名。")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                }
            }
        }
        .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "城市、景点、地名")
        .onChange(of: query) { text in
            completer.search(text)
        }
    }

    private func confirmStep(for item: MKMapItem) -> some View {
        Form {
            Section {
                VStack(alignment: .leading, spacing: 4) {
                    Text(placeTitle(of: item))
                        .font(.headline)
                    if let detail = placeSubtitle(of: item) {
                        Text(detail)
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                    }
                }
                .padding(.vertical, 4)

                DatePicker("到访日期", selection: $day, in: ...Date(), displayedComponents: .date)
            } footer: {
                Text("手动补录的地点会点亮对应的省市县、国家和护照印章，不会触发旅程建议或到达提醒。")
            }

            Section {
                Button {
                    add(item)
                } label: {
                    HStack {
                        Spacer()
                        Label("添加到我的足迹", systemImage: "plus.circle.fill")
                            .font(.headline)
                        Spacer()
                    }
                }
            }
        }
    }

    private func placeTitle(of item: MKMapItem) -> String {
        item.name?.nilIfEmpty ?? item.placemark.name?.nilIfEmpty ?? item.placemark.locality?.nilIfEmpty ?? "未知地点"
    }

    private func placeSubtitle(of item: MKMapItem) -> String? {
        let pm = item.placemark
        let parts = [pm.country, pm.administrativeArea, pm.locality, pm.subLocality, pm.thoroughfare]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty }
            .removingDuplicates()
        let text = parts.joined(separator: " · ")
        guard !text.isEmpty, text != placeTitle(of: item) else { return nil }
        return text
    }

    private func pick(_ result: MKLocalSearchCompletion) {
        resolving = result
        Task {
            defer { resolving = nil }
            let request = MKLocalSearch.Request(completion: result)
            guard let item = try? await MKLocalSearch(request: request).start().mapItems.first else {
                failed = true
                return
            }
            pickedItem = item
            showDateStep = true
        }
    }

    private func add(_ item: MKMapItem) {
        let coord = item.placemark.coordinate
        let stay = ManualVisit.add(
            name: placeTitle(of: item),
            at: coord,
            timeZone: item.timeZone,
            on: day,
            in: store
        )
        tagger.enqueue()
        Task {
            _ = await ChinaRegionsStore.shared.autoMatch(stays: [stay], includeDistricts: true)
        }
        Haptics.success()
        dismiss()
    }
}
