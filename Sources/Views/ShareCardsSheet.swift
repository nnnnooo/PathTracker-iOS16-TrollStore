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
struct ShareCardsPicker: View {
    let cards: [ShareImage]
    var height: CGFloat = 470
    var note: String? = nil

    @State private var currentID: String = ""
    @State private var pickedIDs: [String] = []
    @State private var showingActivitySheet = false

    private var choosing: Bool { cards.count > 1 }
    private var chosenCards: [ShareImage] {
        guard choosing else { return cards }
        return cards.filter { pickedIDs.contains($0.id) }
    }

    var body: some View {
        VStack(spacing: 18) {
            if choosing {
                TabView(selection: $currentID) {
                    ForEach(cards) { card in
                        cardView(card)
                            .padding(.horizontal, 36)
                            .padding(.vertical, 10)
                            .tag(card.id)
                    }
                }
                .tabViewStyle(.page(indexDisplayMode: .never))
                .frame(height: height)
            } else if let card = cards.first {
                cardView(card)
                    .frame(maxWidth: .infinity, maxHeight: height)
                    .padding(.horizontal, 32)
                    .frame(height: height)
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
                .frame(maxWidth: .infinity)
                .frame(height: 52)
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
            .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
            .overlay {
                if choosing {
                    RoundedRectangle(cornerRadius: 22, style: .continuous)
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

/// 统一的分享预览弹窗（先看成品图，再点分享）
struct ShareCardsSheet: View {
    let cards: [ShareImage]
    var title: String = "分享"
    var note: String? = nil
    @Environment(\.dismiss) private var dismiss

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

                ShareCardsPicker(cards: cards, height: 470, note: note)
                    .padding(.vertical, 12)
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
