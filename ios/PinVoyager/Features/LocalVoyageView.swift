import PinVoyagerData
import PinVoyagerDomain
import SwiftUI

struct LocalVoyageView: View {
  @Environment(AppModel.self)
  private var model

  @Environment(SceneRouter.self)
  private var router

  @Environment(\.scenePhase)
  private var phase

  let id: UUID

  @State
  private var privateLocations = false

  @State
  var actions = VoyageOwnerActions()

  @AccessibilityFocusState
  private var focusedPhoto: UUID?

  private var publicationArmed: Bool {
    guard let state = model.workspace else { return false }
    return state.publicationIntents.contains {
      $0.voyageId == id && state.publicationMayProceed($0)
    }
  }

  var body: some View {
    @Bindable
    var actions = actions
    let commands = VoyageOwnerCommands(actions: actions, id: id, model: model)
    if let workspace = model.workspace,
      let voyage = workspace.voyages.first(where: { $0.id == id && !$0.deleted })
    {
      let photos = workspace.photos(for: id)
      List {
        Section {
          VoyageHeading(title: voyage.fields.title, description: voyage.fields.description)
          VisibilityLabel(published: voyage.confirmedPublished)
          Label("Saved on this iPhone", systemImage: "iphone")
          Text(voyage.fields.granularity.label).font(.subheadline)
          if publicationArmed {
            Text(
              model.workspace?.publicationIntents.contains { $0.voyageId == id && $0.isArmed }
                == true
                ? "Publication scheduled. The reviewed version may publish while this device is offline."
                : "Checking whether publication was scheduled. The reviewed version may publish while this device is offline."
            )
          }
        }
        Section {
          Toggle("Private locations (only you)", isOn: $privateLocations)
          VoyageMapView(
            pins: actions.pins(voyage, photos: photos, privateLocations: privateLocations),
            selectedPhotoId: actions.selectedMapPhoto,
            select: commands.openCluster
          )
          Text(
            privateLocations
              ? "Exact recorded locations — private metadata" : "Public location preview"
          ).font(.footnote)
        }
        Section(
          "\(photos.count) photos · \(photos.filter { $0.coordinate == nil }.count) without location"
        ) {
          ForEach(photos) { photo in
            Button(action: actions.openPhoto(photo)) {
              HStack {
                if let remote = photo.serverId, photo.source == nil, photo.offlineCopy == nil {
                  RemoteImage(path: "/api/photos/\(remote)/thumb", accountId: model.activeAccountId)
                    .frame(width: 72, height: 72)
                } else {
                  LocalPhotoImage(photo: photo).frame(width: 72, height: 72)
                }
                VStack(alignment: .leading) {
                  Text(photo.filename).foregroundStyle(.primary)
                  Text(
                    photo.variant == .failed
                      ? "Could not process"
                      : photo.serverId != nil && photo.variant == .pending
                        ? "Processing photo" : photo.transfer.label
                  ).font(
                    .caption
                  ).foregroundStyle(.secondary)
                  if photo.coordinate == nil {
                    Text("No recorded location").font(.caption).foregroundStyle(.secondary)
                  }
                }
              }
            }.swipeActions {
              Button("Replace source", action: actions.recover(photo)).disabled(publicationArmed)
              Button("Remove", role: .destructive, action: actions.confirmRemoval(photo)).disabled(
                publicationArmed
              )
            }.contextMenu {
              Button("Recover or replace source", action: actions.recover(photo)).disabled(
                publicationArmed
              )
            }.accessibilityFocused($focusedPhoto, equals: photo.id)
          }
          Button("Manage photos", action: actions.managePhotos).disabled(publicationArmed)
          Button("Add photos", systemImage: "plus", action: actions.addPhotos).disabled(
            publicationArmed
          )
        }
        Section {
          if !voyage.confirmedPublished {
            Button("Review publication", action: actions.reviewPublication).disabled(
              publicationArmed
            )
          } else {
            Button("Make voyage private", action: actions.confirmUnpublish)
          }
          if let remote = voyage.serverId {
            if voyage.confirmedPublished {
              ShareLink(
                "Share voyage",
                item: model.webOrigin.url(path: ["voyages", remote.uuidString])
              )
            }
            NavigationLink("View website version", value: SceneDestination.voyage(remote))
          }
          if voyage.serverId != nil {
            if photos.contains(where: { $0.offlineCopy != nil }) {
              Label("Website copy available offline", systemImage: "arrow.down.circle.fill")
              Button(
                "Remove downloaded copy",
                role: .destructive,
                action: actions.confirmDownloadRemoval
              )
            }
            Button(
              model.downloadingVoyages.contains(id)
                ? "Downloading website copy…" : "Download website copy",
              action: commands.download
            ).disabled(
              model.offline || !model.signedIn || model.downloadingVoyages.contains(id)
                || model.capabilities?.ownerOfflineDownloads != true
            )
            Text(
              "Downloads contain processed photos, never originals. Offline maps still need a connection."
            ).font(.footnote)
          }
          NavigationLink("Sync details", value: SceneDestination.voyageSync(id))
        }
      }
      .navigationTitle(voyage.fields.title).navigationBarTitleDisplayMode(.inline)
      .safeAreaInset(edge: .bottom) {
        if let photoId = actions.lastRemovedPhoto,
          model.workspace?.canUndoPhotoRemoval([photoId]) == true
        {
          HStack {
            Text("Photo removed")
            Spacer()
            Button("Undo removal", action: commands.undoRemoval(photoId))
          }.padding().background(.regularMaterial)
        }
      }
      .toolbar {
        Button("Edit details", action: actions.editDetails).disabled(
          voyage.serverId != nil && voyage.revision == nil
        )
      }
      .task(
        id: LocalRefreshRequest(voyageId: id, access: model.publicAccess, active: phase == .active)
      ) {
        await actions.observe(id, model: model) {
          actions.canRefresh(phase: phase, testing: AppBootstrap.isUITesting)
        }
      }
      .onChange(of: router.ownerAction, initial: true) { _, action in
        switch action {
        case .edit(let target) where target == id:
          actions.editDetails()
          router.ownerAction = nil
        case .addPhotos(let target) where target == id:
          actions.addPhotos()
          router.ownerAction = nil
        default: break
        }
      }
      .sheet(isPresented: $actions.managing) { ManagePhotosView(voyage: voyage) }
      .sheet(isPresented: $actions.editing) { VoyageEditor(voyage: voyage) }
      .sheet(item: $actions.recovering) { PhotoRecoveryView(photo: $0) }
      .sheet(isPresented: $actions.importing) { PhotoImportView(voyage: voyage) }
      .sheet(isPresented: $actions.publication) { PublicationReview(voyageId: id) }
      .fullScreenCover(
        item: $actions.galleryPhoto,
        onDismiss: { focusedPhoto = actions.galleryAnchor }
      ) { photo in
        OwnerGallery(
          voyageId: id,
          selectedId: photo.id,
          members: actions.galleryMembers,
          showOnMap: actions.showOnMap
        )
      }
      .confirmationDialog(
        "Remove downloaded copy?",
        isPresented: $actions.removeDownload,
        titleVisibility: .visible
      ) {
        Button("Remove download", role: .destructive, action: commands.removeDownload)
      } message: {
        Text("Your website photos and locally imported originals remain saved.")
      }
      .confirmationDialog(
        "Remove this photograph from the voyage?",
        isPresented: $actions.removalPresented,
        titleVisibility: .visible
      ) {
        Button("Remove from voyage", role: .destructive, action: commands.removePhoto)
      } message: {
        Text(
          "If uploaded, the photograph will be deleted from the website when synchronized. Its source is retained until the outcome is known."
        )
      }
      .confirmationDialog(
        "Make voyage private?",
        isPresented: $actions.unpublishConfirmation,
        titleVisibility: .visible
      ) {
        Button("Make voyage private", action: commands.unpublish)
      } message: {
        Text("The voyage remains public until the server confirms unpublication.")
      }
    } else {
      ContentUnavailableView("This voyage is unavailable", systemImage: "suitcase")
    }
  }
}

struct PublicationReview: View {
  @Environment(AppModel.self)
  private var model

  @Environment(\.dismiss)
  private var dismiss

  let voyageId: UUID

  @State
  var accepted = false

  @State
  var queued = false

  var body: some View {
    NavigationStack {
      Form {
        if let workspace = model.workspace,
          let voyage = workspace.voyages.first(where: { $0.id == voyageId })
        {
          Section {
            VoyageHeading(title: voyage.fields.title, description: voyage.fields.description)
            Text(voyage.fields.granularity.label)
            if voyage.fields.granularity == .exact {
              Label("Exact recorded locations will be public", systemImage: "location.fill")
            }
            Text("\(workspace.photos(for: voyageId).count) photos")
            Text(
              "Anyone with the link can view this voyage. It can also appear in Discover and your public profile."
            )
          }
          Section {
            if queued {
              Label("Publication queued on this iPhone", systemImage: "clock")
              Text("This voyage has not been published. Consent expires after seven days.")
            } else {
              Toggle("I approve this exact photo list and location precision", isOn: $accepted)
              Text(
                "The server publishes only after every reviewed photograph is ready. Changes require a fresh review. Consent expires in seven days."
              ).font(.footnote)
              if !model.nativeSupported {
                Text(
                  "This server does not yet support scheduled publication. You can save your review locally; it will remain unpublished."
                ).font(.footnote)
              }
              Button(
                model.offline || !model.nativeSupported
                  ? "Queue publication" : "Publish when ready",
                action: VoyageOwnerActions.submitReview(
                  voyageId,
                  accepted: accepted,
                  queued: $queued,
                  model: model
                )
              ).disabled(!accepted || validationMessage != nil)
              if let validationMessage { Text(validationMessage).foregroundStyle(.secondary) }
            }
          }
        }
      }.navigationTitle("Publication review").toolbar {
        Button("Close", action: dismiss.callAsFunction)
      }
    }
  }

  private var validationMessage: String? {
    VoyageOwnerActions.validationMessage(voyageId, workspace: model.workspace)
  }
}

private struct LocalRefreshRequest: Hashable {
  let voyageId: UUID
  let access: PublicAccess
  let active: Bool
}

@MainActor
struct VoyageOwnerCommands {
  let actions: VoyageOwnerActions
  let id: UUID
  let model: AppModel

  func openCluster(_ members: [UUID]) {
    guard let workspace = model.workspace else { return }
    actions.openCluster(members, photos: workspace.photos(for: id))
  }

  func download() { Task { await model.downloadOwnerCopy(id) } }
  func removeDownload() { Task { await model.removeOwnerCopy(id) } }
  func unpublish() { Task { await actions.unpublish(id, model: model) } }

  func removePhoto() {
    guard let photo = actions.removing else { return }
    actions.removalPresented = false
    Task { await actions.remove(photo, model: model) }
  }

  func undoRemoval(_ photoId: UUID) -> () -> Void {
    { Task { await actions.undoRemoval(photoId, model: model) } }
  }
}

@MainActor
@Observable
final class VoyageOwnerActions {
  var managing = false
  var editing = false
  var importing = false
  var publication = false
  var unpublishConfirmation = false
  var recovering: LocalPhoto?
  private(set) var removing: LocalPhoto?
  var removeDownload = false
  var removalPresented: Bool {
    get { removing != nil }
    set { if !newValue { removing = nil } }
  }

  func editDetails() { editing = true }
  func addPhotos() { importing = true }
  func managePhotos() { managing = true }
  func reviewPublication() { publication = true }
  func confirmUnpublish() { unpublishConfirmation = true }
  func confirmDownloadRemoval() { removeDownload = true }
  func showOnMap(_ id: UUID) { selectedMapPhoto = id }
  func openPhoto(_ photo: LocalPhoto) -> () -> Void { { self.open(photo) } }
  func recover(_ photo: LocalPhoto) -> () -> Void { { self.recovering = photo } }
  func confirmRemoval(_ photo: LocalPhoto) -> () -> Void { { self.removing = photo } }

  var galleryPhoto: LocalPhoto?
  private(set) var galleryMembers: Set<UUID>?
  private(set) var galleryAnchor: UUID?
  var selectedMapPhoto: UUID?
  private(set) var lastRemovedPhoto: UUID?

  func open(_ photo: LocalPhoto) {
    galleryMembers = nil
    galleryAnchor = photo.id
    galleryPhoto = photo
  }

  func openCluster(_ members: [UUID], photos: [LocalPhoto]) {
    let selected = Set(members)
    galleryMembers = selected
    galleryPhoto = photos.first { selected.contains($0.id) }
    galleryAnchor = galleryPhoto?.id
  }

  func pins(_ voyage: LocalVoyage, photos: [LocalPhoto], privateLocations: Bool) -> [MapPhotoPin] {
    photos.compactMap { photo in
      photo.coordinate.map {
        MapPhotoPin(
          id: photo.id,
          coordinate: privateLocations ? $0 : voyage.fields.granularity.apply($0)
        )
      }
    }
  }

  func canRefresh(phase: ScenePhase, testing: Bool) -> Bool {
    !testing && phase == .active
  }

  func observe(_ id: UUID, model: AppModel, isActive: () -> Bool) async {
    try? await ForegroundPolling.observe { () -> [String]? in
      guard isActive(), !model.offline, model.signedIn else { return nil }
      await model.sync()
      await model.refreshVoyage(id)
      return pollingState(id, workspace: model.workspace)
    }
  }

  func pollingState(_ id: UUID, workspace: Workspace?) -> [String]? {
    let photos = workspace?.photos(for: id) ?? []
    let intents = workspace?.publicationIntents.filter { $0.voyageId == id } ?? []
    guard
      photos.contains(where: { $0.serverId != nil && $0.variant == .pending })
        || intents.contains(where: \.isArmed)
    else { return nil }
    return photos.map { "\($0.id):\($0.variant.rawValue)" }
      + intents.map { "\($0.id):\($0.status.rawValue)" }
  }

  func remove(_ photo: LocalPhoto, model: AppModel) async {
    guard let accountId = model.activeAccountId else { return }
    await model.perform {
      try await model.repository.removePhoto(accountId: accountId, photoId: photo.id)
      lastRemovedPhoto = photo.id
    }
  }

  func undoRemoval(_ photoId: UUID, model: AppModel) async {
    guard let accountId = model.activeAccountId else { return }
    await model.perform {
      try await model.repository.undoPhotoRemoval(accountId: accountId, photoId: photoId)
      lastRemovedPhoto = nil
    }
  }

  func unpublish(_ id: UUID, model: AppModel) async {
    guard let accountId = model.activeAccountId else { return }
    await model.perform {
      try await model.repository.unpublish(accountId: accountId, voyageId: id)
    }
    await model.sync()
  }

  static func validationMessage(_ id: UUID, workspace: Workspace?) -> String? {
    guard let state = workspace, let voyage = state.voyages.first(where: { $0.id == id })
    else { return "Open a saved voyage to review publication." }
    do {
      _ = try PublicationIntent.review(voyage: voyage, photos: state.photos(for: id), at: Date())
      return nil
    } catch { return error.localizedDescription }
  }

  static func submitReview(
    _ id: UUID,
    accepted: Bool,
    queued: Binding<Bool>,
    model: AppModel
  ) -> () -> Void {
    {
      Task {
        queued.wrappedValue = await queue(id, accepted: accepted, model: model)
        if queued.wrappedValue { await model.sync() }
      }
    }
  }

  static func queue(_ id: UUID, accepted: Bool, model: AppModel) async -> Bool {
    guard accepted, let accountId = model.activeAccountId else { return false }
    do {
      _ = try await model.repository.queuePublication(accountId: accountId, voyageId: id)
      await model.reloadWorkspace()
      return true
    } catch {
      model.error = error.localizedDescription
      return false
    }
  }
}
