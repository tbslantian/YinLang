import SwiftUI
import PhotosUI
import UniformTypeIdentifiers

struct MusicCardCoverEditor: View {
    @EnvironmentObject private var store: AppStore
    @Environment(\.dismiss) private var dismiss
    let card: MusicCardCover
    @State private var photo: PhotosPickerItem?
    @State private var files = false
    @State private var pending: Data?
    @State private var busy = false
    @State private var error = ""

    var body: some View {
        NavigationStack {
            AndroidForm {
                GeometryReader { proxy in
                    if let pending, let image = UIImage(data: pending) {
                        preview(Image(uiImage: image), size: proxy.size)
                    } else {
                        RemoteImage(url: store.musicCardCover(card)) { preview($0, size: proxy.size) } placeholder: {
                            Color.clear.androidSurface()
                        }
                    }
                }.frame(height: 160).clipShape(RoundedRectangle(cornerRadius: 16))
                PhotosPicker(selection: $photo, matching: .images) {
                    Label("从照片选择封面", systemImage: "photo")
                }.disabled(busy)
                Button { files = true } label: { Label("从文件选择封面", systemImage: "folder") }.disabled(busy)
                if pending != nil {
                    Button("保存封面") { save(pending) }.buttonStyle(AndroidButtonStyle(primary: true)).disabled(busy)
                }
                if store.musicCardCover(card) != nil {
                    Button("恢复自动封面", role: .destructive) { save(nil) }.disabled(busy)
                }
                if busy { ProgressView("正在读取封面…") }
                if !error.isEmpty { ErrorPanel(text: error) }
            }.androidPage("更换卡片封面", category: card.title) { Button("关闭") { dismiss() }.disabled(busy) }
        }
        .presentationDetents([.medium, .large])
        .interactiveDismissDisabled(busy)
        .onChange(of: photo) { _, selection in
            guard let selection else { return }
            busy = true; error = ""
            Task {
                defer { busy = false; photo = nil }
                do {
                    guard let data = try await selection.loadTransferable(type: Data.self) else { throw AppFailure.message("未能读取所选照片") }
                    pending = try await Task.detached(priority: .userInitiated) { try PlaylistCoverImage.prepareCard(data) }.value
                } catch { self.error = error.localizedDescription }
            }
        }
        .fileImporter(isPresented: $files, allowedContentTypes: [.image]) { result in
            busy = true; error = ""
            Task {
                defer { busy = false }
                do {
                    let url = try result.get()
                    pending = try await Task.detached(priority: .userInitiated) {
                        try PlaylistCoverImage.prepareCard(PlaylistCoverImage.readFile(url))
                    }.value
                } catch { self.error = error.localizedDescription }
            }
        }
    }

    private func preview(_ image: Image, size: CGSize) -> some View {
        image.resizable().scaledToFill().frame(width: size.width, height: size.height).clipped()
    }

    private func save(_ jpeg: Data?) {
        do { try store.saveMusicCardCover(card, jpeg: jpeg); dismiss() }
        catch { self.error = error.localizedDescription }
    }
}
