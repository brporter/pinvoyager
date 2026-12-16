import PinVoyagerData
import PinVoyagerDomain
import SwiftUI

struct ConflictResolutionView: View {
  @Environment(AppModel.self)
  private var model

  @Environment(\.dismiss)
  private var dismiss

  let operation: OutboxOperation

  @State
  private var session: ResolutionSession

  init(operation: OutboxOperation, draft: ResolutionDraft = ResolutionDraft()) {
    self.init(operation: operation, session: ResolutionSession(draft: draft))
  }

  init(operation: OutboxOperation, session: ResolutionSession) {
    self.operation = operation
    _session = State(initialValue: session)
  }

  var body: some View {
    ResolutionForm(
      model: model,
      operation: operation,
      session: session,
      close: dismiss.callAsFunction
    )
  }
}

struct ResolutionForm: View {
  let model: AppModel
  let operation: OutboxOperation
  @Bindable
  var session: ResolutionSession
  let close: () -> Void
  @State
  private var publicConsent = false

  func save() { session.save(model: model, operation: operation, dismiss: close) }
  func recover() { session.recover(model: model, operation: operation, dismiss: close) }
  func discard() { session.discard(model: model, operation: operation, dismiss: close) }
  func confirmDiscard() { session.discardConfirmation = true }
  func load() async { await session.load(model: model, operation: operation) }
  func retry() { Task { await load() } }
  func changed(_: ConflictReview?, _ value: ConflictReview?) {
    session.persist(value, model: model, operation: operation)
  }
  func choice(_ key: String) -> Binding<FieldResolution> {
    Binding(
      get: { session.draft.choices[key] ?? .needsChoice },
      set: { session.draft.choices[key] = $0 }
    )
  }
  func move(_ offsets: IndexSet, _ destination: Int) {
    session.draft.combined.move(fromOffsets: offsets, toOffset: destination)
  }
  func add(_ photo: LocalPhoto) -> () -> Void {
    { session.addAgain(photo, model: model, publicConsent: publicConsent) }
  }
  var photoOptions: ForEach<[ResolutionDraft.PhotoReview], ResolutionDraft.PhotoReview, some View> {
    ForEach(ResolutionDraft.PhotoReview.allCases, id: \.self) {
      Text($0.rawValue).tag(Optional($0))
    }
  }
  var disabled: Bool {
    if session.saving { return true }
    if model.offline { return false }
    if requiresVisibilityReview { return session.draft.makePrivate == nil }
    guard session.draft.workingReview?.fieldsChosen == true else { return true }
    return requiresPhotoReview && session.draft.photoReview == nil
  }

  private var requiresPhotoReview: Bool {
    switch operation.kind {
    case .order, .removePhoto: true
    default: false
    }
  }

  private var requiresVisibilityReview: Bool {
    if case .unpublish = operation.kind { true } else { false }
  }

  private var voyage: LocalVoyage? {
    session.voyage(model, operation)
  }

  var body: some View {
    Form {
      if voyage != nil, let review = session.draft.workingReview {
        Section {
          Text(
            "This voyage changed on the website. Choose which values to keep. Your saved photo files are preserved."
          )
        }
        if requiresVisibilityReview {
          Section("Website visibility") {
            VisibilityLabel(published: review.published)
            Picker("Visibility resolution", selection: $session.draft.makePrivate) {
              Text("Choose a version").tag(Bool?.none)
              Text("Keep website visibility").tag(Optional(false))
              Text("Make voyage private").tag(Optional(true))
            }
            Text(
              "Making this voyage private requires a new revision-checked request. It remains public until the server confirms that request."
            )
            .font(.footnote)
          }
        } else {
          field(
            "title",
            label: "Voyage name",
            mine: review.mine.title,
            theirs: review.website.title
          )
          field(
            "description",
            label: "Description",
            mine: review.mine.description ?? "",
            theirs: review.website.description ?? ""
          )
          field(
            "granularity",
            label: "Public location precision",
            mine: review.mine.granularity.label,
            theirs: review.website.granularity.label
          )
        }
        if !requiresVisibilityReview {
          Section("Public location preview") {
            PrecisionPreview(
              granularity: review.resolvedFields.granularity,
              coordinate: model.workspace?.photos(for: review.voyageId).compactMap(\.coordinate)
                .first
            )
          }
        }
        if requiresPhotoReview { photoComparison(review) }
        Button(model.offline ? "Save resolution on this iPhone" : "Save resolution", action: save)
          .disabled(disabled)
        if session.savedLocally { Label("Resolution saved on this iPhone", systemImage: "iphone") }
        if model.offline {
          Text(
            "Your choices can be saved locally. Connect to submit a revision-checked resolution."
          )
        }
        if let error = session.error { ErrorNotice(message: error) }
      } else if session.unavailable {
        Section {
          Text(
            "The destination is unavailable. A missing voyage may have been deleted or its access may have changed. Your saved work remains on this device."
          )
          Button("Keep as a new private voyage", action: recover)
          Text(
            "Recovery includes verified available originals or processed owner downloads. Processed copies cannot restore the original file or its embedded capture metadata."
          ).font(.footnote)
          NavigationLink("Export local work", value: SceneDestination.export)
          Button("Discard local work", role: .destructive, action: confirmDiscard)
          if let error = session.error { ErrorNotice(message: error) }
        }
      } else if let error = session.error {
        ErrorNotice(message: error, retry: retry)
      } else {
        ProgressView("Loading website version")
      }
    }.navigationTitle("Resolve changes").task(load)
      .confirmationDialog(
        "Discard this voyage's local files and edits?",
        isPresented: $session.discardConfirmation,
        titleVisibility: .visible
      ) {
        Button("Discard files and edits", role: .destructive, action: discard)
      } message: {
        Text(
          "Export anything you want to keep first. This removes local sources and working copies and stops their pending work. It does not delete another website voyage."
        )
      }
      .toolbar { if session.draft.photoReview == .arrange { EditButton() } }
      .onChange(of: session.draft.workingReview, changed)
  }

  @ViewBuilder
  private func field(
    _ key: String,
    label: String,
    mine: String,
    theirs: String
  )
    -> some View
  {
    Section(label) {
      LabeledContent("Your saved version", value: mine)
      LabeledContent("Website version", value: theirs)
      Picker(
        label,
        selection: choice(key)
      ) {
        Text("Choose a version").tag(FieldResolution.needsChoice)
        Text("Use mine").tag(FieldResolution.local)
        Text("Use website").tag(FieldResolution.remote)
      }
    }
  }

  @ViewBuilder
  private func photoComparison(_ review: ConflictReview) -> some View {
    let photos = session.photos(for: review.voyageId, model: model)
    let websiteIDs = Set(review.websitePhotos)
    Section("Your saved photo order") {
      ForEach(photos) { photo in savedPhoto(photo, websiteIDs: websiteIDs) }
    }
    Section("Website photo order") {
      ForEach(review.websitePhotos, id: \.self) { id in
        Text(photoName(.website(id)))
      }
    }
    photoResolution(photos, review: review, websiteIDs: websiteIDs)
  }

  func savedPhoto(_ photo: LocalPhoto, websiteIDs: Set<UUID>) -> some View {
    VStack(alignment: .leading) {
      Text(photo.filename)
      if let id = photo.serverId, !websiteIDs.contains(id) {
        Text("Deleted on the website").font(.caption)
      } else if photo.serverId == nil {
        Text("Added on this iPhone").font(.caption)
      }
    }
  }

  @ViewBuilder
  private func photoResolution(
    _ photos: [LocalPhoto],
    review: ConflictReview,
    websiteIDs: Set<UUID>
  ) -> some View {
    Section("Resolve photo membership and order") {
      Picker("Photo resolution", selection: $session.draft.photoReview) {
        Text("Choose a photo resolution").tag(ResolutionDraft.PhotoReview?.none)
        photoOptions
      }
      Text("Website deletions stay deleted. Local original files remain available in your export.")
    }
    if session.draft.photoReview == .arrange {
      Section("Combined photo order") {
        ForEach(session.draft.combined, id: \.self) { Text(photoName($0)) }
          .onMove(perform: move)
      }
    }
    let removed = photos.filter {
      $0.serverId.map { !websiteIDs.contains($0) } == true && $0.source != nil
    }
    if !removed.isEmpty {
      Section("Retained sources for website deletions") {
        if review.published {
          Toggle("Added photos will become public as they upload", isOn: $publicConsent)
        }
        ForEach(removed) { photo in
          VStack(alignment: .leading) {
            Text(photo.filename)
            Button(
              session.draft.readded.contains(photo.id)
                ? "Added with a new upload identity" : "Add again as a new photo",
              action: add(photo)
            ).disabled(
              session.draft.readded.contains(photo.id) || (review.published && !publicConsent)
            )
          }
        }
      }
    }
  }

  func photoName(_ item: PhotoConflictItem) -> String {
    let photo = model.workspace?.photos.first { photo in
      switch item {
      case .website(let id): photo.serverId == id && photo.voyageId == operation.voyageId
      case .local(let id): photo.id == id
      }
    }
    if let photo { return photo.filename }
    if case .website(let id) = item,
      let position = session.draft.review?.websitePhotos.firstIndex(of: id)
    {
      return "Website photo \(position + 1)"
    }
    return "Saved photograph"
  }
}

@MainActor
@Observable
final class ResolutionSession {
  var discardConfirmation = false
  var draft: ResolutionDraft
  var error: String?
  private(set) var savedLocally = false
  private(set) var unavailable = false
  private(set) var saving = false
  private var finished = false
  private var persistenceTask: Task<Void, Never>?

  init(draft: ResolutionDraft = ResolutionDraft()) {
    self.draft = draft
  }

  func voyage(_ model: AppModel, _ operation: OutboxOperation) -> LocalVoyage? {
    model.workspace?.voyages.first { $0.id == operation.voyageId }
  }

  @discardableResult
  func addAgain(_ photo: LocalPhoto, model: AppModel, publicConsent: Bool) -> Task<Void, Never>? {
    guard let account = model.activeAccountId else { return nil }
    return Task {
      do {
        let id = try await model.repository.addAgain(
          accountId: account,
          photoId: photo.id,
          publicConsent: publicConsent
        )
        self.draft.combined.append(.local(id))
        self.draft.readded.insert(photo.id)
        await model.reloadWorkspace()
      } catch { self.error = error.localizedDescription }
    }
  }

  @discardableResult
  func discard(
    model: AppModel,
    operation: OutboxOperation,
    dismiss: @escaping () -> Void
  ) -> Task<Void, Never>? {
    guard let account = model.activeAccountId, let id = voyage(model, operation)?.id,
      let discard = model.localDiscard
    else { return nil }
    return Task {
      do {
        try await discard.discardUnavailable(accountId: account, voyageId: id)
        await model.reloadWorkspace()
        dismiss()
      } catch { self.error = error.localizedDescription }
    }
  }

  @discardableResult
  func recover(
    model: AppModel,
    operation: OutboxOperation,
    dismiss: @escaping () -> Void
  ) -> Task<Void, Never>? {
    guard let account = model.activeAccountId, let id = voyage(model, operation)?.id,
      let vault = model.vault
    else { return nil }
    return Task {
      do {
        _ = try await DraftRecoveryService(store: model.store, vault: vault).recover(
          accountId: account,
          voyageId: id
        )
        await model.reloadWorkspace()
        model.scheduleSync()
        dismiss()
      } catch { self.error = error.localizedDescription }
    }
  }

  func persist(_ value: ConflictReview?, model: AppModel, operation: OutboxOperation) {
    guard !finished, !saving, let value, let account = model.activeAccountId else { return }
    let previous = persistenceTask
    previous?.cancel()
    persistenceTask = Task {
      await previous?.value
      guard !Task.isCancelled else { return }
      do {
        try await service(model).save(value, accountId: account, operationId: operation.id)
      } catch { self.error = error.localizedDescription }
    }
  }

  private func service(_ model: AppModel) -> ConflictReviewService {
    ConflictReviewService(store: model.store, remote: model.client)
  }

  func photos(for id: UUID, model: AppModel) -> [LocalPhoto] {
    model.workspace?.photos(for: id) ?? []
  }

  private func display(_ value: ConflictReview, model: AppModel) {
    draft = ResolutionDraft(value, photos: photos(for: value.voyageId, model: model))
  }

  func load(model: AppModel, operation: OutboxOperation) async {
    guard voyage(model, operation)?.serverId != nil, let account = model.activeAccountId else {
      error = "No remote voyage is mapped. Export local work or keep it as a new private voyage."
      return
    }
    let access = model.publicAccess
    do {
      let value = try await service(model).load(
        accountId: account,
        operationId: operation.id,
        online: !model.offline
      )
      guard access == model.publicAccess, !Task.isCancelled else { return }
      display(value, model: model)
    } catch {
      guard access == model.publicAccess, !Task.isCancelled else { return }
      if let error = error as? APIError, error.status == 404 {
        unavailable = true
      } else {
        self.error = error.localizedDescription
      }
    }
  }

  @discardableResult
  func save(
    model: AppModel,
    operation: OutboxOperation,
    dismiss: @escaping () -> Void
  ) -> Task<Void, Never>? {
    guard let value = draft.workingReview, let account = model.activeAccountId else { return nil }
    saving = true
    error = nil
    return Task {
      defer { saving = false }
      do {
        await persistenceTask?.value
        switch try await service(model).apply(
          value,
          accountId: account,
          operationId: operation.id,
          online: !model.offline
        )
        {
        case .savedLocally:
          savedLocally = true
          await model.reloadWorkspace()
        case .needsReview(let latest):
          display(latest, model: model)
          error =
            "The website changed again. Your choices were kept. Review the updated version before saving."
        case .resolved:
          finished = true
          await model.reloadWorkspace()
          dismiss()
          await model.sync()
        }
      } catch { self.error = error.localizedDescription }
    }
  }
}

struct ResolutionDraft {
  enum PhotoReview: String, CaseIterable {
    case append = "Use website order and append my new photos"
    case arrange = "Arrange combined photos"
    case website = "Keep website version"
  }

  var review: ConflictReview?
  var choices: [String: FieldResolution] = [:]
  var readded: Set<UUID> = []
  var makePrivate: Bool?
  var photoReview: PhotoReview?
  var combined: [PhotoConflictItem] = []

  init() {}

  var workingReview: ConflictReview? {
    guard var review else { return nil }
    review.choices = choices
    review.makePrivate = makePrivate
    review.readded = readded
    switch photoReview {
    case .append: review.photoChoice = .websiteAppendingLocal
    case .website: review.photoChoice = .website
    case .arrange: review.photoChoice = .arranged(combined)
    case nil: review.photoChoice = nil
    }
    return review
  }

  init(_ value: ConflictReview, photos: [LocalPhoto]) {
    review = value
    makePrivate = value.makePrivate
    choices = value.choices
    readded = value.readded
    switch value.photoChoice {
    case .website: photoReview = .website
    case .websiteAppendingLocal: photoReview = .append
    case .arranged: photoReview = .arrange
    case nil: photoReview = nil
    }
    if case .arranged(let items) = value.photoChoice {
      combined = items
    } else {
      combined =
        value.websitePhotos.map(PhotoConflictItem.website)
        + photos.filter { $0.voyageId == value.voyageId && $0.serverId == nil }.map {
          .local($0.id)
        }
    }
  }
}
