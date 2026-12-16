import PinVoyagerData
import PinVoyagerDomain
import SwiftUI

struct VoyageEditor: View {
  @Environment(AppModel.self)
  private var model

  @Environment(SceneRouter.self)
  private var router

  @Environment(\.dismiss)
  private var dismiss

  @Environment(\.scenePhase)
  private var scenePhase

  var voyage: LocalVoyage?

  @State
  var draft = VoyageDraft()

  private var publicationArmed: Bool {
    guard let state = model.workspace else { return false }
    return state.publicationIntents.contains {
      $0.voyageId == voyage?.id && state.publicationMayProceed($0)
    }
  }

  var body: some View {
    @Bindable
    var draft = draft
    let actions = VoyageEditorActions(
      draft: draft,
      model: model,
      router: router,
      dismiss: dismiss.callAsFunction
    )
    NavigationStack {
      Form {
        if publicationArmed {
          Section {
            Text(
              "The earlier reviewed version may still publish. These edits stay on this iPhone. Cancel scheduled publication in Sync before applying them to the voyage."
            )
          }
        }
        if voyage?.confirmedPublished == true {
          Section { Text("Saved changes will update the public voyage when synchronized.") }
        }
        Section("Voyage details") {
          TextField("Voyage name", text: $draft.fields.title).accessibilityIdentifier("Voyage name")
          if draft.fields.title.unicodeScalars.count > 180 {
            Text("\(draft.fields.title.unicodeScalars.count) / 200 characters").font(.caption)
          }
          TextEditor(text: $draft.descriptionText)
            .frame(height: 180).accessibilityLabel("Description")
          if draft.descriptionText.unicodeScalars.count > 7_500 {
            Text("\(draft.descriptionText.unicodeScalars.count) / 8,000 characters").font(
              .caption
            ).accessibilityIdentifier("voyage.description-count")
          }
        }
        Section {
          Button(action: draft.showPrecision) {
            LabeledContent("Location precision", value: draft.fields.granularity.label)
          }.accessibilityIdentifier("Location precision")
          Text(
            "This controls locations shown publicly. Original photo locations remain available to you. Photos can reveal places through their content too."
          ).font(.footnote)
          if draft.fields.granularity == .exact {
            Label("Exact recorded locations will be public", systemImage: "location.fill")
              .foregroundStyle(.orange)
          }
        }
        if let fieldError = draft.fieldError { Section { ErrorNotice(message: fieldError) } }
        Section {
          if voyage == nil {
            Button("Add photos", action: actions.save(addPhotos: true))
              .disabled(draft.saving).frame(maxWidth: .infinity, minHeight: 44)
              .buttonStyle(.borderedProminent)
          }
          Button(
            voyage == nil
              ? "Save draft and close"
              : publicationArmed ? "Save working copy on this iPhone" : "Save changes",
            action: actions.save(workingCopyOnly: publicationArmed)
          )
          .disabled(draft.saving).frame(maxWidth: .infinity, minHeight: 44).buttonStyle(
            .borderedProminent
          )
          if voyage == nil {
            Text(
              "Your draft is saved on this iPhone before synchronization. Publication requires a separate review."
            ).font(.footnote)
          }
        }
      }
      .navigationTitle(voyage == nil ? "New voyage" : "Edit voyage")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button(voyage == nil ? "Close" : "Cancel", action: actions.close)
        }
      }
      .confirmationDialog(
        voyage == nil ? "Keep this draft?" : "Discard these edits?",
        isPresented: $draft.closeConfirmation,
        titleVisibility: .visible
      ) {
        if voyage == nil {
          Button("Keep draft", action: actions.keep)
        }
        Button(
          voyage == nil ? "Discard draft" : "Discard edits",
          role: .destructive,
          action: actions.discard
        )
        Button("Continue editing", role: .cancel, action: actions.continueEditing)
      }
    }
    .sheet(isPresented: $draft.showingPrecision) {
      PrecisionPickerView(
        initial: draft.fields.granularity,
        coordinate: voyage.flatMap { saved in
          model.workspace?.photos(for: saved.id).compactMap(\.coordinate).first
        },
        confirm: draft.choosePrecision
      )
    }
    .interactiveDismissDisabled(draft.dirty)
    .onAppear {
      guard model.activeAccountId != nil else { return }
      draft.load(voyage, model: model)
      registerNavigationSave()
    }
    .onChange(of: draft.fields) { _, _ in
      registerNavigationSave()
      draft.schedulePersistence(model)
    }
    .onChange(of: scenePhase, actions.phaseChanged)
    .onDisappear {
      router.beforeNavigation = nil
      draft.disappear(model)
    }
  }

  private func registerNavigationSave() {
    router.beforeNavigation = { [draft, model, dismiss] in
      try await draft.saveBeforeNavigation(model)
      dismiss()
    }
  }
}

@MainActor
struct VoyageEditorActions {
  let draft: VoyageDraft
  let model: AppModel
  let router: SceneRouter
  let dismiss: () -> Void

  func phaseChanged(_ previous: ScenePhase, _ phase: ScenePhase) {
    if phase != .active { draft.flush(model) }
  }

  func close() {
    if draft.dirty { draft.closeConfirmation = true } else { dismiss() }
  }

  func continueEditing() { draft.closeConfirmation = false }

  func keep() {
    Task { if await draft.keep(model) { dismiss() } }
  }

  func discard() {
    Task { if await draft.discard(model) { dismiss() } }
  }

  func save(workingCopyOnly: Bool = false, addPhotos: Bool = false) -> () -> Void {
    {
      Task {
        if await draft.save(
          model,
          router: router,
          workingCopyOnly: workingCopyOnly,
          addPhotos: addPhotos
        ) {
          dismiss()
          await model.sync()
        }
      }
    }
  }
}

@MainActor
@Observable
final class VoyageDraft {
  var fields = VoyageFields()
  var showingPrecision = false
  var closeConfirmation = false
  var descriptionText: String {
    get { fields.description ?? "" }
    set { fields.description = newValue }
  }

  func showPrecision() { showingPrecision = true }
  func choosePrecision(_ precision: Granularity) { fields.granularity = precision }

  private(set) var fieldError: String?
  private(set) var saving = false
  private var original: VoyageFields?
  private var session: VoyageEditSession?
  private var finished = false
  private var persistenceTask: Task<Void, Never>?

  var dirty: Bool {
    original.map { $0 != fields } ?? (!fields.title.isEmpty || !(fields.description ?? "").isEmpty)
  }

  func load(_ voyage: LocalVoyage?, model: AppModel) {
    guard session == nil, let account = model.activeAccountId else { return }
    session = VoyageEditSession(
      accountId: account,
      voyageId: voyage?.id,
      repository: model.repository
    )
    original = voyage?.fields
    if let voyage {
      fields =
        model.workspace?.workingCopies.first(where: { $0.voyageId == voyage.id })?.fields
        ?? voyage.fields
    } else {
      fields = model.workspace?.scratch ?? VoyageFields()
    }
  }

  func schedulePersistence(_ model: AppModel) {
    guard session != nil else { return }
    persistenceTask?.cancel()
    persistenceTask = Task { [weak self] in
      try? await Task.sleep(for: .milliseconds(300))
      guard !Task.isCancelled else { return }
      _ = await self?.persist(model)
    }
  }

  func flush(_ model: AppModel) {
    persistenceTask?.cancel()
    persistenceTask = Task { _ = await persist(model) }
  }

  func disappear(_ model: AppModel) {
    persistenceTask?.cancel()
    if !finished && dirty { flush(model) }
  }

  func saveBeforeNavigation(_ model: AppModel) async throws {
    guard let session, model.activeAccountId == session.accountId else {
      throw WorkspaceError.locked
    }
    persistenceTask?.cancel()
    try await session.saveWorkingCopy(fields)
    await model.reloadWorkspace()
  }

  private func persist(_ model: AppModel) async -> Bool {
    guard !finished, !Task.isCancelled, let session, model.activeAccountId == session.accountId
    else { return false }
    do {
      try await session.saveWorkingCopy(fields)
      await model.reloadWorkspace()
      return true
    } catch {
      fieldError = error.localizedDescription
      return false
    }
  }

  func keep(_ model: AppModel) async -> Bool {
    guard await persist(model) else { return false }
    finished = true
    persistenceTask?.cancel()
    return true
  }

  func discard(_ model: AppModel) async -> Bool {
    guard let session, model.activeAccountId == session.accountId else { return false }
    persistenceTask?.cancel()
    do {
      try await session.discardWorkingCopy()
      finished = true
      await model.reloadWorkspace()
      return true
    } catch {
      fieldError = error.localizedDescription
      return false
    }
  }

  func save(
    _ model: AppModel,
    router: SceneRouter,
    workingCopyOnly: Bool,
    addPhotos: Bool = false
  ) async -> Bool {
    guard !saving, !finished, let session, model.activeAccountId == session.accountId else {
      return false
    }
    saving = true
    persistenceTask?.cancel()
    defer { saving = false }
    do {
      let savedId: UUID?
      if workingCopyOnly {
        try await session.saveWorkingCopy(fields)
        savedId = session.voyageId
      } else {
        savedId = try await session.commit(fields)
      }
      await model.reloadWorkspace()
      guard model.activeAccountId == session.accountId else { return false }
      if session.voyageId == nil, let savedId {
        router.creationCompleted(voyageId: savedId, addPhotos: addPhotos)
      }
      finished = true
      return true
    } catch {
      fieldError = error.localizedDescription
      return false
    }
  }
}
