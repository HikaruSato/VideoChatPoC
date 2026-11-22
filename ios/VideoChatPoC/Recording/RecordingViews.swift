import AVKit
import CoreTransferable
import SwiftUI
import UniformTypeIdentifiers

struct RecordingStatus: View {
    let control: RecordingControl

    var body: some View {
        if let status = control.stage.status {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Label(status, systemImage: control.stage.emphasizesRecording ? "record.circle.fill" : "video")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(control.stage.emphasizesRecording ? Color.red : Color.primary)
                    Spacer()
                    if control.stage.canStop {
                        Button("停止", role: .destructive) { control.stop() }
                            .font(.subheadline)
                    }
                }
                if case .incoming = control.stage {
                    Text("許可すると、双方の映像と音声が相手のiPhoneに保存されます。")
                        .font(.footnote)
                    HStack {
                        Button("拒否", role: .cancel) { control.answer(allow: false) }
                            .buttonStyle(.bordered)
                        Button("許可") { control.answer(allow: true) }
                            .buttonStyle(.borderedProminent)
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.regularMaterial)
        }
    }
}

struct RecordingsView: View {
    let control: RecordingControl
    @State private var files: [URL] = []

    var body: some View {
        List(files, id: \.self) { file in
            NavigationLink {
                RecordingPlayback(file: file)
            } label: {
                Label(file.deletingPathExtension().lastPathComponent, systemImage: "film")
                    .lineLimit(2)
            }
        }
        .overlay {
            if files.isEmpty {
                ContentUnavailableView("録画はまだありません", systemImage: "film")
            }
        }
        .navigationTitle("録画")
        .task(id: control.lastSaved) { files = RecordingFiles.list() }
    }
}

private struct RecordingPlayback: View {
    let file: URL
    @State private var player: AVPlayer?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VideoPlayer(player: player)
                .aspectRatio(16.0 / 9.0, contentMode: .fit)
                .clipShape(.rect(cornerRadius: 12))
            ShareLink(item: RecordingExport(file: file), preview: SharePreview(file.lastPathComponent)) {
                Label("MP4を共有", systemImage: "square.and.arrow.up")
            }
            Spacer()
        }
        .padding()
        .navigationTitle("録画を再生")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { player = AVPlayer(url: file) }
        .onDisappear { player?.pause(); player = nil }
    }
}

private struct RecordingExport: Transferable {
    let file: URL

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(exportedContentType: .mpeg4Movie) { SentTransferredFile($0.file) }
    }
}
