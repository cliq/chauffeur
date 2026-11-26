import SwiftUI
import PhotosUI
import UIKit
import UniformTypeIdentifiers
import ChauffeurRemoteProtocol
import ChauffeurRemoteClient
import ChauffeurTerminalInterface

/// Sends photos, a copied image or files to the Mac and pastes the paths the Mac saved them at into the terminal,
/// so screenshots can be handed to an agent.
struct FileUploadButton: View {
    var model: MobileAppModel
    let adapter: any TerminalEngineAdapter
    @State private var choosingPhoto = false
    @State private var choosingFile = false
    @State private var photos: [PhotosPickerItem] = []
    @State private var progress: Double?
    @State private var failure: String?

    var body: some View {
        Menu {
            Button("Photo Library", systemImage: "photo.on.rectangle") { choosingPhoto = true }
                .accessibilityIdentifier("upload-photo")
            Button("Paste Image", systemImage: "doc.on.clipboard") { Task { await send([{ try Self.pastedImage() }]) } }
                .accessibilityIdentifier("upload-paste")
            Button("Files", systemImage: "folder") { choosingFile = true }
                .accessibilityIdentifier("upload-file")
        } label: {
            Group {
                if let progress {
                    ProgressView(value: progress)
                        .progressViewStyle(.circular)
                        .controlSize(.small)
                } else {
                    Image(systemName: "paperclip")
                }
            }
            .font(.subheadline)
            .frame(minWidth: 20)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
        }
        .menuStyle(.button)
        .buttonStyle(.bordered)
        .disabled(progress != nil)
        .accessibilityLabel(progress == nil ? "Send photo or file" : "Sending file")
        .accessibilityIdentifier("key-upload")
        .photosPicker(isPresented: $choosingPhoto, selection: $photos, maxSelectionCount: Self.maxItems,
                      selectionBehavior: .ordered, matching: .images)
        .fileImporter(isPresented: $choosingFile, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
            switch result {
            case .success(let urls):
                guard urls.count <= Self.maxItems else {
                    failure = "Choose at most \(Self.maxItems) files at a time."
                    return
                }
                Task { await send(urls.map { url in { try Self.file(at: url) } }) }
            case .failure(let error): failure = error.localizedDescription
            }
        }
        .onChange(of: photos) { _, items in
            guard !items.isEmpty else { return }
            photos = []
            Task { await send(items.map { item in { try await Self.photo(item) } }) }
        }
        .alert("Could not send the file", isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(failure ?? "")
        }
    }

    private static let maxItems = 20

    /// Uploads one item at a time so the progress ring fills once across the whole selection. Items that
    /// fail are skipped; the paths of the rest are still pasted, in the order they were chosen.
    private func send(_ loads: [() async throws -> (data: Data, filename: String)]) async {
        guard !loads.isEmpty else { return }
        progress = 0
        defer { progress = nil }
        var paths: [String] = []
        var errors: [String] = []
        for (index, load) in loads.enumerated() {
            do {
                let file = try await load()
                let path = try await model.uploadFile(file.data, filename: file.filename) {
                    progress = (Double(index) + $0) / Double(loads.count)
                }
                paths.append(path)
            } catch let error as RemoteClientError {
                errors.append(error.userMessage)
                // Every later upload would fail the same way.
                if case .disconnected = error { break }
            } catch {
                errors.append(error.localizedDescription)
            }
        }
        if !paths.isEmpty {
            // A trailing space lets the next word follow the last path directly.
            adapter.paste(paths.joined(separator: " ") + " ")
            adapter.focus()
        }
        if let first = errors.first {
            failure = loads.count == 1 ? first : "\(errors.count) of \(loads.count) items could not be sent. \(first)"
        }
    }

    /// Screenshots arrive as PNG and keep their format; formats agents may not read, such as
    /// HEIC, are converted to JPEG.
    private static func photo(_ item: PhotosPickerItem) async throws -> (data: Data, filename: String) {
        guard let data = try await item.loadTransferable(type: Data.self) else {
            throw CocoaError(.fileReadUnknown, userInfo: [NSLocalizedDescriptionKey: "The photo could not be loaded."])
        }
        let type = item.supportedContentTypes.first { $0.conforms(to: .image) }
        let stamp = stamp()
        if let type, type.conforms(to: .png) { return (data, "screenshot-\(stamp).png") }
        if let type, type.conforms(to: .jpeg) || type.conforms(to: .gif), let ext = type.preferredFilenameExtension { return (data, "photo-\(stamp).\(ext)") }
        guard let jpeg = UIImage(data: data)?.jpegData(compressionQuality: 0.9) else {
            throw CocoaError(.fileReadCorruptFile, userInfo: [NSLocalizedDescriptionKey: "The photo's format is not supported."])
        }
        return (jpeg, "photo-\(stamp).jpg")
    }

    /// The clipboard's image in the format it was copied as when agents can read it, else as PNG.
    /// Reading it may ask the user to allow the paste.
    private static func pastedImage() throws -> (data: Data, filename: String) {
        let pasteboard = UIPasteboard.general
        guard pasteboard.hasImages else {
            throw CocoaError(.fileReadNoSuchFile, userInfo: [NSLocalizedDescriptionKey: "There is no image on the clipboard."])
        }
        for type in [UTType.png, .jpeg, .gif] {
            if let data = pasteboard.data(forPasteboardType: type.identifier), let ext = type.preferredFilenameExtension {
                return (data, "pasted-\(stamp()).\(ext)")
            }
        }
        guard let png = pasteboard.image?.pngData() else {
            throw CocoaError(.fileReadCorruptFile, userInfo: [NSLocalizedDescriptionKey: "The copied image's format is not supported."])
        }
        return (png, "pasted-\(stamp()).png")
    }

    private static func stamp() -> String {
        Date.now.formatted(.iso8601.year().month().day().dateSeparator(.dash).time(includingFractionalSeconds: false).timeSeparator(.omitted))
    }

    private static func file(at url: URL) throws -> (data: Data, filename: String) {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        if let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, Int64(size) > UploadFileChunkRequest.maxTotalBytes {
            throw CocoaError(.fileReadTooLarge, userInfo: [NSLocalizedDescriptionKey: "Files can be at most \(UploadFileChunkRequest.maxTotalBytes / 1_048_576) MB."])
        }
        return (try Data(contentsOf: url), url.lastPathComponent)
    }
}
