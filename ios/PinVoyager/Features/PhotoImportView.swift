import CoreTransferable
import PhotosUI
import PinVoyagerData
import PinVoyagerDomain
import SwiftUI
import UniformTypeIdentifiers

struct SelectedPhotoFile: Transferable {
  let url: URL

  static var transferRepresentation: some TransferRepresentation {
    FileRepresentation(importedContentType: .image) { received in
      try copy(received.file)
    }
  }

  static func copy(_ file: URL) throws -> Self {
    let destination = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      .appendingPathExtension(file.pathExtension)
    try FileManager.default.copyItem(at: file, to: destination)
    return Self(url: destination)
  }
}

struct PickerPhotoSource: PhotoAcquiring {
  let item: PhotosPickerItem
  let filename: String

  func acquire() async throws -> URL {
    guard let file = try await item.loadTransferable(type: SelectedPhotoFile.self) else {
      throw FileVaultError.missingSource
    }
    return file.url
  }
}

struct PhotoImportView: View {
  @Environment(AppModel.self)
  private var model

  @Environment(\.dismiss)
  private var dismiss

  let voyage: LocalVoyage

  @State
  private var selection: [PhotosPickerItem] = []

  @State
  var batch = VoyagePhotoImport()

  private var preparing: Bool { batch.presentation?.preparing == true }

  @State
  private var camera = false

  var body: some View {
    @Bindable
    var batch = batch
    NavigationStack {
      List {
        Section {
          Text(voyage.fields.title).font(.headline)
          if voyage.confirmedPublished {
            Toggle("New photos will become public as they upload", isOn: $batch.publicConsent)
            Text("You can make the voyage private from its review screen before adding photos.")
              .font(.footnote)
          }
          if model.workspace?.policy.wifiOnly == true {
            Toggle("Allow cellular for this import only", isOn: $batch.cellularException)
              .disabled(preparing)
          }
          PhotosPicker(
            selection: $selection,
            maxSelectionCount: 100,
            selectionBehavior: .ordered,
            matching: .images,
            preferredItemEncoding: .current
          ) {
            Label("Choose photos", systemImage: "photo.on.rectangle.angled")
          }.disabled(preparing || (voyage.confirmedPublished && !batch.publicConsent))
          Button("Take photo", systemImage: "camera") { camera = true }.disabled(
            preparing || (voyage.confirmedPublished && !batch.publicConsent)
          )
        }
        if preparing {
          Section {
            ProgressView(batch.presentation?.progress ?? "Saving selected photographs")
            Button("Stop importing remaining photos", role: .destructive) {
              Task { await batch.presentation?.stop() }
            }
          }
        }
        ForEach(Array((batch.presentation?.failures ?? []).enumerated()), id: \.offset) {
          _,
          failure in
          ErrorNotice(message: failure)
        }
        Section("Saved photos") {
          ForEach(model.workspace?.photos(for: voyage.id) ?? []) { photo in
            HStack {
              LocalPhotoImage(photo: photo).frame(width: 64, height: 64)
              VStack(alignment: .leading) {
                Text(photo.filename)
                Text(photo.transfer.label).font(.caption).foregroundStyle(.secondary)
              }
            }
          }
        }
      }
      .navigationTitle("Add photos")
      .toolbar { Button("Close") { dismiss() }.disabled(preparing) }
      .onChange(of: selection) { _, items in Task { await importSelection(items) } }
      .fullScreenCover(isPresented: $camera) {
        CameraView(controller: model.makeCamera()) { url in
          try await batch.saveImportedFile(url, voyage: voyage, model: model)
        }
      }
    }.interactiveDismissDisabled(preparing)
  }

  private func importSelection(_ items: [PhotosPickerItem]) async {
    let sources = items.enumerated().map {
      PickerPhotoSource(item: $0.element, filename: "Photo \($0.offset + 1)")
    }
    if await batch.importSelection(sources, voyage: voyage, model: model) {
      selection = []
      await model.sync()
    }
  }
}

@MainActor
@Observable
final class VoyagePhotoImport {
  private(set) var presentation: PhotoImportPresentation?
  var publicConsent = false
  var cellularException = false

  func importSelection(
    _ sources: [any PhotoAcquiring],
    voyage: LocalVoyage,
    model: AppModel
  ) async -> Bool {
    guard !sources.isEmpty, presentation?.preparing != true,
      let accountId = model.activeAccountId, accountId == voyage.ownerId, let vault = model.vault
    else { return false }
    let presentation =
      self.presentation
      ?? PhotoImportPresentation(
        service: PhotoImportService(store: model.store, vault: vault)
      )
    self.presentation = presentation
    await presentation.importPhotos(
      sources,
      accountId: accountId,
      voyageId: voyage.id,
      maxBytes: model.capabilities?.maxUploadBytes ?? 25 * 1_024 * 1_024,
      publicConsent: publicConsent,
      cellularException: cellularException
    ) { await model.reloadWorkspace() }
    cellularException = false
    return true
  }

  func saveImportedFile(_ url: URL, voyage: LocalVoyage, model: AppModel) async throws {
    guard let accountId = model.activeAccountId, accountId == voyage.ownerId,
      let vault = model.vault
    else {
      throw WorkspaceError.locked
    }
    try await PhotoImportService(store: model.store, vault: vault).saveFile(
      url,
      accountId: accountId,
      voyageId: voyage.id,
      maxBytes: model.capabilities?.maxUploadBytes ?? 25 * 1_024 * 1_024,
      publicConsent: publicConsent,
      cellularException: cellularException
    )
    cellularException = false
    await model.reloadWorkspace()
    model.scheduleSync()
  }
}
