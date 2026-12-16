import PinVoyagerData
import PinVoyagerDomain
import SwiftUI

struct ManagePhotosView: View {
  @Environment(AppModel.self)
  private var model

  @Environment(\.dismiss)
  private var dismiss

  let voyage: LocalVoyage

  @State
  var management = PhotoManagement()

  private var armed: Bool {
    guard let state = model.workspace else { return false }
    return state.publicationIntents.contains {
      $0.voyageId == voyage.id && state.publicationMayProceed($0)
    }
  }

  var body: some View {
    @Bindable
    var management = management
    let actions = PhotoManagementActions(management: management, voyage: voyage, model: model)
    let photos = actions.photos
    let ids = actions.ids
    NavigationStack {
      List {
        Section {
          if voyage.confirmedPublished {
            Text("Saved order and removals will change the public voyage when synchronized.")
          }
          if management.reordering {
            Text(
              "Move photos, then save the complete order. New arrivals append to your arrangement."
            )
          } else if management.selecting {
            Text("\(management.arrangement.selected.count) selected")
          }
          if let error = management.error { ErrorNotice(message: error) }
        }
        ForEach(management.arrangement.ids, id: \.self) { id in
          if let photo = photos.first(where: { $0.id == id }) {
            HStack {
              if management.selecting {
                Button(action: management.toggleSelection(id)) {
                  Image(
                    systemName: management.arrangement.selected.contains(id)
                      ? "checkmark.circle.fill" : "circle"
                  )
                  .frame(width: 44, height: 44).contentShape(Rectangle())
                }.accessibilityLabel("Select \(photo.filename)")
                  .accessibilityValue(
                    management.arrangement.selected.contains(id) ? "Selected" : "Not selected"
                  )
              }
              LocalPhotoImage(photo: photo).frame(width: 52, height: 52)
              Text(photo.filename)
              if management.reordering {
                Spacer()
                Button(action: management.move(id, by: -1)) {
                  Image(systemName: "arrow.up").frame(width: 44, height: 44).contentShape(
                    Rectangle()
                  )
                }
                .accessibilityLabel("Move \(photo.filename) earlier")
                .disabled(management.arrangement.ids.first == id)
                Button(action: management.move(id, by: 1)) {
                  Image(systemName: "arrow.down").frame(width: 44, height: 44).contentShape(
                    Rectangle()
                  )
                }
                .accessibilityLabel("Move \(photo.filename) later")
                .disabled(management.arrangement.ids.last == id)
              }
            }.buttonStyle(.borderless)
          }
        }.onMove(perform: management.move)
        Section {
          if management.reordering {
            Button("Save order", action: actions.saveOrder).disabled(
              management.saving || management.arrangement.ids == ids || armed
            )
            Button("Cancel order changes", role: .cancel, action: actions.cancelOrder)
          } else {
            Button(
              management.selecting ? "Done selecting" : "Select",
              action: actions.toggleSelection
            ).disabled(armed)
            if management.selecting {
              Button("Remove selected", role: .destructive, action: management.confirmRemoval)
                .disabled(management.arrangement.selected.isEmpty || management.saving || armed)
            } else {
              Button("Reorder", action: management.reorder).disabled(photos.count < 2 || armed)
              Button("Add photos", systemImage: "plus", action: management.addPhotos).disabled(
                armed
              )
            }
          }
        }
      }
      .environment(\.editMode, .constant(management.reordering ? .active : .inactive))
      .navigationTitle("Manage photos").navigationBarTitleDisplayMode(.inline)
      .toolbar {
        Button("Done", action: dismiss.callAsFunction).disabled(
          management.reordering || management.saving
        )
      }
      .onAppear { management.arrangement.reset(ids) }
      .onChange(of: ids) { _, value in
        management.reconcile(value)
      }
      .safeAreaInset(edge: .bottom) {
        if model.workspace?.canUndoPhotoRemoval(management.removed) == true {
          HStack {
            Text("Photos removed")
            Spacer()
            Button("Undo removals", action: actions.undoRemoval).disabled(management.saving)
          }.padding().background(.regularMaterial)
        }
      }
      .interactiveDismissDisabled(management.reordering || management.saving)
      .sheet(isPresented: $management.importing) { PhotoImportView(voyage: voyage) }
      .confirmationDialog(
        "Remove \(management.arrangement.selected.count) photographs?",
        isPresented: $management.removalConfirmation,
        titleVisibility: .visible
      ) {
        Button(
          "Remove \(management.arrangement.selected.count) photographs",
          role: .destructive,
          action: actions.removeSelected
        )
      } message: {
        Text(
          "Uploaded photos will be deleted from this voyage and the website when synchronized. Sources stay saved until uncertain uploads and removals have been checked."
        )
      }
    }
  }
}

@MainActor
struct PhotoManagementActions {
  let management: PhotoManagement
  let voyage: LocalVoyage
  let model: AppModel

  var photos: [LocalPhoto] { model.workspace?.photos(for: voyage.id) ?? [] }
  var ids: [UUID] { photos.map(\.id) }

  func cancelOrder() {
    management.arrangement.reset(ids)
    management.reordering = false
  }

  func toggleSelection() {
    management.selecting.toggle()
    management.arrangement.reset(ids)
  }

  func saveOrder() { Task { await management.saveOrder(voyage, model: model) } }
  func removeSelected() { Task { await management.removeSelected(voyage, model: model) } }
  func undoRemoval() { Task { await management.undoRemoval(voyage, model: model) } }
}

@MainActor
@Observable
final class PhotoManagement {
  var arrangement = PhotoArrangement(ids: [])
  var importing = false
  var removalConfirmation = false
  var selecting = false
  var reordering = false
  private(set) var removed: Set<UUID> = []
  private(set) var saving = false
  private(set) var error: String?

  func reorder() { reordering = true }
  func addPhotos() { importing = true }
  func confirmRemoval() { removalConfirmation = true }

  func toggleSelection(_ id: UUID) -> () -> Void {
    { self.arrangement.toggleSelection(id) }
  }

  func move(_ id: UUID, by offset: Int) -> () -> Void {
    { self.arrangement.move(id, by: offset) }
  }

  func move(_ indices: IndexSet, to destination: Int) {
    var order = arrangement.ids
    order.move(fromOffsets: indices, toOffset: destination)
    arrangement.setOrder(order)
  }

  func reconcile(_ ids: [UUID]) {
    arrangement.reconcile(ids)
    if !reordering { arrangement.setOrder(ids) }
  }

  func saveOrder(_ voyage: LocalVoyage, model: AppModel) async {
    let order = arrangement.ids
    await commit(voyage, model: model) {
      try await model.repository.reorder(
        accountId: voyage.ownerId,
        voyageId: voyage.id,
        photoIds: order
      )
      reordering = false
    }
  }

  func removeSelected(_ voyage: LocalVoyage, model: AppModel) async {
    let selected = arrangement.selected
    await commit(voyage, model: model) {
      try await model.repository.removePhotos(
        accountId: voyage.ownerId,
        voyageId: voyage.id,
        photoIds: selected
      )
      removed = selected
    }
  }

  func undoRemoval(_ voyage: LocalVoyage, model: AppModel) async {
    await commit(voyage, model: model) {
      try await model.repository.undoPhotoRemovals(
        accountId: voyage.ownerId,
        voyageId: voyage.id,
        photoIds: removed
      )
      removed = []
    }
  }

  private func commit(
    _ voyage: LocalVoyage,
    model: AppModel,
    command: @MainActor () async throws -> Void
  ) async {
    guard model.activeAccountId == voyage.ownerId, !saving else { return }
    saving = true
    error = nil
    defer { saving = false }
    do {
      try await command()
      await model.cancelIneligibleTransfers?(voyage.ownerId)
      await model.reloadWorkspace()
      await model.sync()
    } catch { self.error = error.localizedDescription }
  }
}
