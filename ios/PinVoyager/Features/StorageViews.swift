import PinVoyagerData
import PinVoyagerDomain
import SwiftUI

struct StorageSettingsSections: View {
  @Environment(AppModel.self)
  private var model

  @State
  private var storage = StorageSettingsPresentation()

  var body: some View {
    Section("Storage") {
      LabeledContent("Unsynced photos", value: size(storage.usage.unsyncedPhotos))
      LabeledContent("Kept originals", value: size(storage.usage.keptOriginals))
      LabeledContent("Offline voyages", value: size(storage.usage.offlineVoyages))
      LabeledContent("Temporary image cache", value: size(storage.usage.temporaryImageCache))
      Toggle(
        "Keep uploaded originals on this device",
        isOn: storage.keepOriginals(model: model)
      )
      Text(
        "Pending, failed and uncertain photos are kept. Cleanup requires a ready server photo and a verified local owner copy. The server cannot return your original uploads."
      )
      .font(.footnote)
      if model.workspace != nil {
        NavigationLink("Manage downloads", value: SceneDestination.downloads)
        Button("Remove uploaded originals", action: storage.requestManualCleanup)
        NavigationLink("Export local draft", value: SceneDestination.export)
      }
      Button("Clear temporary cache") {
        Task { await storage.clearCache(model: model) }
      }
      Text(
        "Local drafts are excluded from automatic cloud backup. Deleting the app or losing the device can lose unsynced work."
      )
      .font(.footnote)
    }
    .task(id: model.activeAccountId) { await storage.refresh(model: model) }
    .alert("Remove eligible uploaded originals?", isPresented: $storage.confirmCleanup) {
      Button(
        "Remove eligible originals",
        role: .destructive,
        action: SettingsAction.run(storage.removeOriginals, model: model)
      )
      Button("Cancel", role: .cancel, action: storage.cancelCleanup)
    } message: {
      Text(
        "Export originals you want to keep first. Website variants and offline downloads do not contain the original file or its embedded metadata."
      )
    }
  }

  private func size(_ bytes: Int64) -> String {
    ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
  }
}

@MainActor
@Observable
final class StorageSettingsPresentation {
  private(set) var usage = StorageBreakdown()
  var confirmCleanup = false
  private var changePreference = false

  func keepOriginals(model: AppModel) -> Binding<Bool> {
    Binding(
      get: { (model.workspace?.policy ?? model.guestPolicy).keepOriginals },
      set: { keep in
        if keep {
          let account = model.activeAccountId
          Task { await model.setPreference(.keepOriginals, value: true, accountId: account) }
        } else {
          self.requestCleanup(changePreference: true)
        }
      }
    )
  }

  func requestManualCleanup() { requestCleanup(changePreference: false) }

  func cancelCleanup() {
    changePreference = false
    confirmCleanup = false
  }

  private func requestCleanup(changePreference: Bool) {
    self.changePreference = changePreference
    confirmCleanup = true
  }

  func removeOriginals(model: AppModel) async {
    if changePreference {
      await model.setPreference(.keepOriginals, value: false, accountId: model.activeAccountId)
    } else {
      await model.removeUploadedOriginals()
    }
    await refresh(model: model)
  }

  func clearCache(model: AppModel) async {
    do {
      try await model.client.imageCache?.clear()
      await refresh(model: model)
    } catch { model.error = error.localizedDescription }
  }

  func refresh(model: AppModel) async {
    let account = model.activeAccountId
    do {
      var breakdown = StorageBreakdown()
      if let account, let storage = model.storage {
        breakdown = try await storage.breakdown(accountId: account)
      } else {
        breakdown.temporaryImageCache = try await model.client.imageCache?.byteCount() ?? 0
      }
      guard model.activeAccountId == account, !Task.isCancelled else { return }
      usage = breakdown
    } catch {
      guard model.activeAccountId == account, !Task.isCancelled else { return }
      usage = StorageBreakdown()
      model.error = error.localizedDescription
    }
  }
}

@MainActor
@Observable
final class DownloadRemoval {
  private(set) var voyageId: UUID?

  var confirming: Binding<Bool> {
    Binding(
      get: { self.voyageId != nil },
      set: { if !$0 { self.voyageId = nil } }
    )
  }

  func request(_ id: UUID) -> () -> Void {
    { self.voyageId = id }
  }

  func confirm(model: AppModel) -> () -> Void {
    {
      guard let id = self.voyageId else { return }
      self.voyageId = nil
      Task { await model.removeOwnerCopy(id) }
    }
  }
}

struct ManageDownloadsView: View {
  @Environment(AppModel.self)
  private var model

  @State
  private var removal = DownloadRemoval()

  var body: some View {
    List {
      if let workspace = model.workspace {
        ForEach(model.localVoyages.filter { $0.serverId != nil }) { voyage in
          Section(voyage.fields.title) {
            let photos = workspace.photos(for: voyage.id)
            let copies = photos.compactMap(\.offlineCopy)
            Text("\(copies.count) of \(photos.count) photos saved for offline use")
            if let date = copies.map(\.savedAt).min() {
              Text("Last saved \(date.formatted())").font(.caption)
            }
            Button(
              model.downloadingVoyages.contains(voyage.id)
                ? "Downloading" : "Download or resume owner copy"
            ) {
              Task { await model.downloadOwnerCopy(voyage.id) }
            }.disabled(
              model.offline || !model.signedIn || model.downloadingVoyages.contains(voyage.id)
            )
            if !copies.isEmpty {
              Button("Remove download", role: .destructive, action: removal.request(voyage.id))
            }
          }
        }
      }
      Text(
        "Downloads include private metadata, thumbnails and display images. Full-size variants download when requested. Basemap tiles may be unavailable offline."
      )
      .font(.footnote)
    }.navigationTitle("Manage downloads")
      .confirmationDialog(
        "Remove this voyage's offline download?",
        isPresented: removal.confirming,
        titleVisibility: .visible
      ) {
        Button("Remove download", role: .destructive, action: removal.confirm(model: model))
      } message: {
        Text(
          "Imported originals and website photos are kept. Connect again to download another owner copy."
        )
      }
  }
}

struct ExportVoyagePickerView: View {
  @Environment(AppModel.self)
  private var model

  var body: some View {
    List {
      ForEach((model.workspace?.voyages ?? []).sorted { $0.fields.title < $1.fields.title }) {
        voyage in
        NavigationLink(voyage.fields.title, value: SceneDestination.exportVoyage(voyage.id))
      }
    }.navigationTitle("Export local draft")
  }
}

struct ExportFilesPicker: UIViewControllerRepresentable {
  let url: URL
  let completed: (URL?) -> Void

  func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
    let picker = UIDocumentPickerViewController(forExporting: [url], asCopy: true)
    picker.delegate = context.coordinator
    return picker
  }

  func updateUIViewController(_ picker: UIDocumentPickerViewController, context: Context) {}

  func makeCoordinator() -> Coordinator { Coordinator(completed: completed) }

  final class Coordinator: NSObject, UIDocumentPickerDelegate {
    let completed: (URL?) -> Void

    init(completed: @escaping (URL?) -> Void) { self.completed = completed }

    func documentPicker(
      _ controller: UIDocumentPickerViewController,
      didPickDocumentsAt urls: [URL]
    ) { completed(urls.first) }

    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) { completed(nil) }
  }
}

struct ExportVoyageView: View {
  @Environment(AppModel.self)
  private var model

  let voyageId: UUID

  @State
  private var export: VoyageExport

  init(voyageId: UUID, export: VoyageExport = VoyageExport()) {
    self.voyageId = voyageId
    _export = State(initialValue: export)
  }

  var body: some View {
    Form {
      if let preview = export.preview {
        LabeledContent("Original files included", value: String(preview.includedFiles))
        LabeledContent(
          "Original bytes",
          value: ByteCountFormatter.string(fromByteCount: preview.byteCount, countStyle: .file)
        )
        Text(
          "Voyage metadata, private locations and retained sources for removed photos are included."
        )
        Text("Exact photo locations may be included.").font(.footnote)
        if !preview.missingOriginals.isEmpty {
          Section("Originals unavailable on this device") {
            ForEach(Array(preview.missingOriginals.enumerated()), id: \.offset) { _, name in
              Text(name)
            }
            Text(
              "These originals are listed in the export preview; replacement files are not created."
            ).font(.footnote)
          }
        }
        Button("Prepare export of local work") {
          Task { await export.prepare(model: model, voyageId: voyageId) }
        }.disabled(export.preparing)
      }
      if export.preparing { ProgressView("Preparing export") }
      if let export = export.archive {
        ShareLink("Export local work", item: export)
        Button("Save export to Files", action: self.export.saveToFiles)
      }
    }.navigationTitle("Export voyage")
      .task { await export.load(model: model, voyageId: voyageId) }
      .sheet(isPresented: $export.savingToFiles) {
        if let archive = export.archive {
          ExportFilesPicker(url: archive) { _ in export.savingToFiles = false }
        }
      }
  }
}

@MainActor
@Observable
final class VoyageExport {
  var savingToFiles = false

  func saveToFiles() { savingToFiles = true }
  private(set) var preview: FileVault.ExportPreview?
  private(set) var archive: URL?
  private(set) var preparing = false

  func load(model: AppModel, voyageId: UUID) async {
    guard let workspace = model.workspace else { return }
    do { preview = try await model.vault?.exportPreview(workspace, voyageId: voyageId) } catch {
      model.error = error.localizedDescription
    }
  }

  func prepare(model: AppModel, voyageId: UUID) async {
    guard !preparing, let workspace = model.workspace, let vault = model.vault else { return }
    preparing = true
    defer { preparing = false }
    do {
      let url = try await vault.exportArchive(
        workspace,
        voyageId: voyageId,
        destination: URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
          .appendingPathComponent("PinVoyager-export")
      )
      archive = url
    } catch { model.error = error.localizedDescription }
  }
}
