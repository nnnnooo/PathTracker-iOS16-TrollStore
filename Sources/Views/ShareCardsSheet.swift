import SwiftUI
import UIKit

/// 一张可分享的图片卡片（支持单张预览或多张勾选打包分享）
struct ShareImage: Identifiable {
    let id: String
    var title: String = ""
    let image: UIImage
}

/// 统一的分享图片选择器（iOS 16 原生适配）：
/// - 单张时直接居中预览成品图 + 底部「分享」按钮
/// - 多张时支持左右滑动浏览、点击右上角圆点多选、底部胶囊快速切换，一次打包分享多张
/// - 支持根据图片比例与屏幕方向/可用空间自动调整预览尺寸，横屏与横图均不裁切
struct ShareCardsPicker: View {
    let cards: [ShareImage]
    var height: CGFloat? = nil
    var note: String? = nil

    @State private var currentID: String = ""
    @State private var pickedIDs: [String] = []
    @State private var showingActivitySheet = false

    private var choosing: Bool { cards.count > 1 }
    private var chosenCards: [ShareImage] {
        guard choosing else { return cards }
        return cards.filter { pickedIDs.contains($0.id) }
    }

    private var activeImageAspect: CGFloat {
        let active = cards.first(where: { $0.id == currentID }) ?? cards.first
        guard let img = active?.image, img.size.height > 0 else { return 0.75 }
        return max(0.35, min(2.6, img.size.width / img.size.height))
    }

    var body: some View {
        GeometryReader { geo in
            let isLandscapeViewport = geo.size.width > geo.size.height
            let horizontalPad: CGFloat = choosing ? (isLandscapeViewport ? 48 : 32) : (isLandscapeViewport ? 36 : 24)
            let reservedBottom: CGFloat = (choosing ? 128 : 88) + (note?.isEmpty == false ? 28 : 0) + 28
            let maxCardHeight = max(140, geo.size.height - reservedBottom)
            let maxCardWidth = max(180, geo.size.width - horizontalPad * 2)
            let aspectFitHeight = maxCardWidth / activeImageAspect
            let resolvedHeight: CGFloat = {
                if let fixed = height {
                    return min(fixed, maxCardHeight)
                }
                return min(maxCardHeight, max(160, aspectFitHeight))
            }()

            VStack(spacing: isLandscapeViewport ? 10 : 12) {
                Spacer(minLength: isLandscapeViewport ? 4 : 8)
                    .frame(maxHeight: isLandscapeViewport ? 12 : 20)

                if choosing {
                    TabView(selection: $currentID) {
                        ForEach(cards) { card in
                            cardView(card)
                                .padding(.horizontal, horizontalPad)
                                .padding(.vertical, 4)
                                .tag(card.id)
                        }
                    }
                    .tabViewStyle(.page(indexDisplayMode: .never))
                    .frame(height: resolvedHeight)
                } else if let card = cards.first {
                    cardView(card)
                        .frame(maxWidth: maxCardWidth, maxHeight: resolvedHeight)
                        .padding(.horizontal, horizontalPad)
                }

                if choosing {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(cards) { card in
                                let isCurrent = currentID == card.id
                                let isPicked = pickedIDs.contains(card.id)
                                Button {
                                    Haptics.selection()
                                    withAnimation(.easeInOut(duration: 0.22)) {
                                        currentID = card.id
                                    }
                                } label: {
                                    HStack(spacing: 4) {
                                        if isPicked {
                                            Image(systemName: "checkmark")
                                                .font(.caption2.weight(.heavy))
                                        }
                                        Text(card.title)
                                    }
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundColor(isCurrent ? .black : .white.opacity(0.78))
                                    .padding(.horizontal, 12)
                                    .frame(height: 32)
                                    .background(
                                        isCurrent ? Color.white : Color.white.opacity(0.14),
                                        in: Capsule()
                                    )
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.horizontal, 24)
                    }
                }

                Spacer(minLength: isLandscapeViewport ? 10 : 20)

                Button {
                    guard !chosenCards.isEmpty else { return }
                    Haptics.medium()
                    showingActivitySheet = true
                } label: {
                    Label(
                        chosenCards.count > 1 ? "分享 \(chosenCards.count) 张" : "分享",
                        systemImage: "square.and.arrow.up"
                    )
                    .font(.headline)
                    .foregroundColor(.black)
                    .frame(maxWidth: isLandscapeViewport ? 360 : .infinity)
                    .frame(height: isLandscapeViewport ? 44 : 50)
                    .background(
                        Color.white.opacity(chosenCards.isEmpty ? 0.35 : 1.0),
                        in: Capsule()
                    )
                }
                .buttonStyle(.plain)
                .disabled(chosenCards.isEmpty)
                .padding(.horizontal, 40)
                .animation(.easeInOut(duration: 0.2), value: chosenCards.count)

                if let note, !note.isEmpty {
                    Label(note, systemImage: "eye.slash")
                        .font(.footnote)
                        .foregroundColor(.white.opacity(0.55))
                }

                Spacer(minLength: isLandscapeViewport ? 6 : 14)
                    .frame(maxHeight: isLandscapeViewport ? 14 : 24)
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
        .onAppear {
            syncInitialSelection()
        }
        .onChange(of: cards.map(\.id)) { _ in
            syncInitialSelection()
        }
        .sheet(isPresented: $showingActivitySheet) {
            ShareActivityViewController(items: chosenCards.map(\.image))
        }
    }

    private func syncInitialSelection() {
        let validIDs = Set(cards.map(\.id))
        if currentID.isEmpty || !validIDs.contains(currentID) {
            currentID = cards.first?.id ?? ""
        }
        pickedIDs = pickedIDs.filter { validIDs.contains($0) }
        if pickedIDs.isEmpty, let first = cards.first {
            pickedIDs = [first.id]
        }
    }

    private func cardView(_ card: ShareImage) -> some View {
        let isPicked = pickedIDs.contains(card.id)
        return Image(uiImage: card.image)
            .resizable()
            .scaledToFit()
            .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
            .overlay {
                if choosing {
                    RoundedRectangle(cornerRadius: 20, style: .continuous)
                        .strokeBorder(Color.white.opacity(isPicked ? 0.85 : 0.16), lineWidth: 1.5)
                }
            }
            .overlay(alignment: .topTrailing) {
                if choosing {
                    Image(systemName: isPicked ? "checkmark.circle.fill" : "circle")
                        .font(.title2)
                        .foregroundColor(isPicked ? .white : .white.opacity(0.85))
                        .background(
                            Circle()
                                .fill(isPicked ? Color.accentColor : Color.black.opacity(0.42))
                                .padding(2)
                        )
                        .padding(10)
                }
            }
            .shadow(color: .black.opacity(0.45), radius: 20, y: 10)
            .contentShape(Rectangle())
            .onTapGesture {
                toggle(card)
            }
            .accessibilityLabel(card.title.isEmpty ? "分享卡片" : card.title)
    }

    private func toggle(_ card: ShareImage) {
        guard choosing else { return }
        Haptics.selection()
        withAnimation(.easeInOut(duration: 0.18)) {
            if let idx = pickedIDs.firstIndex(of: card.id) {
                pickedIDs.remove(at: idx)
            } else {
                pickedIDs.append(card.id)
                currentID = card.id
            }
        }
    }
}

/// 统一的分享预览弹窗（根据图片比例与横竖屏自适应弹窗高度）
struct ShareCardsSheet: View {
    let cards: [ShareImage]
    var title: String = "分享"
    var note: String? = nil
    @Environment(\.dismiss) private var dismiss

    private var adaptiveDetents: Set<PresentationDetent> {
        let bounds = UIScreen.main.bounds
        let isLandscapeScreen = bounds.width > bounds.height
        if isLandscapeScreen {
            return [.large]
        }
        guard cards.count == 1, let img = cards.first?.image, img.size.height > 0 else {
            return [.large]
        }
        let aspect = max(0.35, min(2.6, img.size.width / img.size.height))
        let previewWidth = max(220, bounds.width - 48)
        let previewHeight = previewWidth / aspect
        let chromeHeight: CGFloat = 156 + (note?.isEmpty == false ? 28 : 0)
        let targetHeight = min(bounds.height * 0.90, max(360, previewHeight + chromeHeight))
        if targetHeight < bounds.height * 0.78 {
            return [.height(targetHeight), .large]
        }
        return [.large]
    }

    var body: some View {
        NavigationStack {
            ZStack {
                LinearGradient(
                    colors: [
                        Color(red: 0.05, green: 0.07, blue: 0.16),
                        Color(red: 0.09, green: 0.08, blue: 0.18),
                        Color.black
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .ignoresSafeArea()

                ShareCardsPicker(cards: cards, height: nil, note: note)
                    .padding(.vertical, 8)
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button {
                        dismiss()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.subheadline.weight(.semibold))
                            .foregroundColor(.white)
                    }
                }
            }
        }
        .preferredColorScheme(.dark)
        .presentationDetents(adaptiveDetents)
        .presentationDragIndicator(.visible)
    }
}

struct ShareActivityViewController: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}
