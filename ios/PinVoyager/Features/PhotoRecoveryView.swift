import PhotosUI
import PinVoyagerData
import PinVoyagerDomain
import SwiftUI

struct PhotoRecoveryView: View {
  @Environment(AppModel.self)
  private var model

  @Environment(\.dismiss)
  private var dismiss

  let photo: LocalPhoto

  @State
  private var recovery = PhotoRecovery()

  var body: some View {
    RecoveryForm(model: model, photo: photo, recovery: recovery, close: dismiss.callAsFunction)
  }
}

struct RecoveryForm: View {
  let model: AppModel
  let photo: LocalPhoto
  @Bindable
  var recovery: PhotoRecovery
  let close: () -> Void
  private var published: Bool {
    model.workspace?.voyages.first { $0.id == photo.voyageId }?.confirmedPublished == true
  }

  var body: some View {
    NavigationStack {
      Form {
        Section {
          Text(photo.filename).font(.headline)
          Text(
            "A replacement gets a new upload identity. Your current photo stays in the voyage until the replacement is saved. Imported originals remain available in your local export."
          )
          if published {
            Toggle(
              "The replacement will become public as it uploads",
              isOn: $recovery.publicConsent
            )
          }
          PhotosPicker(
            selection: $recovery.selected,
            matching: .images,
            preferredItemEncoding: .current
          ) {
            Label("Choose a replacement source", systemImage: "photo")
          }.disabled(disabled)
        }
        if photo.source != nil {
          Section("Smaller supported copy") {
            Text(
              "Create a JPEG with fewer pixels. Location and capture date are retained when recorded. The original bytes are kept."
            )
            Picker("JPEG longest edge", selection: $recovery.maximum) {
              ForEach([512, 1024, 2048], id: \.self) { Text("\($0) pixels").tag($0) }
            }
            Button("Create smaller JPEG copy", action: smaller)
              .disabled(disabled)
          }
        }
        if recovery.working { ProgressView("Saving replacement") }
        if let error = recovery.error { ErrorNotice(message: error) }
      }.navigationTitle("Recover photograph")
        .toolbar { Button("Close", action: close).disabled(recovery.working) }
        .onChange(of: recovery.selected, selected)
    }.interactiveDismissDisabled(recovery.working)
  }

  var disabled: Bool { recovery.working || (published && !recovery.publicConsent) }

  func smaller() { Task { await recover(.smaller(recovery.maximum)) } }
  func selected(_: PhotosPickerItem?, _ item: PhotosPickerItem?) {
    if let item {
      let source = PickerPhotoSource(item: item, filename: photo.filename)
      Task { await recover(.replacement(source)) }
    }
  }

  func recover(_ source: PhotoRecovery.Source) async {
    guard !recovery.working else { return }
    defer { recovery.selected = nil }
    if await recovery.save(
      source,
      photo: photo,
      model: model,
      publicConsent: recovery.publicConsent
    ) {
      close()
    }
  }
}

@MainActor
@Observable
final class PhotoRecovery {
  enum Source {
    case smaller(Int)
    case replacement(any PhotoAcquiring)
  }

  var selected: PhotosPickerItem?
  var maximum = 2048
  var publicConsent = false
  private(set) var working = false
  private(set) var error: String?

  func save(
    _ source: Source,
    photo: LocalPhoto,
    model: AppModel,
    publicConsent: Bool
  ) async -> Bool {
    guard !working, let accountId = model.activeAccountId, let vault = model.vault else {
      return false
    }
    working = true
    error = nil
    defer { working = false }
    let importer = PhotoImportService(store: model.store, vault: vault)
    let limit = model.capabilities?.maxUploadBytes ?? 25 * 1_024 * 1_024
    do {
      switch source {
      case .smaller(let maximum):
        try await importer.makeSmallerCopy(
          accountId: accountId,
          photoId: photo.id,
          maxBytes: limit,
          maxDimension: maximum,
          publicConsent: publicConsent
        )
      case .replacement(let replacement):
        try await importer.replace(
          replacement,
          accountId: accountId,
          photoId: photo.id,
          maxBytes: limit,
          publicConsent: publicConsent
        )
      }
      await model.reloadWorkspace()
      model.scheduleSync()
      return true
    } catch {
      self.error = error.localizedDescription
      return false
    }
  }
}
