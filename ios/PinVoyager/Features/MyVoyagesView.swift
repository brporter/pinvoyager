import PinVoyagerData
import PinVoyagerDomain
import SwiftUI

struct MyVoyagesView: View {
  @Environment(AppModel.self)
  private var model

  @Environment(SceneRouter.self)
  private var router

  @State
  private var selection = VoyageListSelection()

  var body: VoyageList {
    VoyageList(model: model, router: router, selection: selection)
  }
}

@Observable
final class VoyageListSelection {
  var search = ""
  var filter = "All"
  var deleting: LocalVoyage?

  func confirm(_ voyage: LocalVoyage) -> () -> Void {
    { self.deleting = voyage }
  }
}

struct VoyageList: View {
  let model: AppModel
  let router: SceneRouter
  @Bindable
  var selection: VoyageListSelection

  var body: some View {
    Group {
      if model.workspace == nil {
        ContentUnavailableView {
          Label("Sign in to see your voyages", systemImage: "suitcase")
        } description: {
          Text("Your drafts and photographs stay with your account.")
        } actions: {
          Button("Sign in", action: signIn).buttonStyle(.borderedProminent)
        }
      } else {
        List {
          Picker("Visibility", selection: $selection.filter) {
            visibilityOptions
          }.pickerStyle(.segmented)
          if model.workspace?.scratch != nil {
            Button("Continue unfinished draft", action: continueDraft)
          }
          if voyages.isEmpty {
            ContentUnavailableView {
              Label(
                selection.search.isEmpty ? "No saved voyages" : "No matching saved voyages",
                systemImage: "suitcase"
              )
            } actions: {
              Button("Create a voyage", action: create)
            }
          }
          if let workspace = model.workspace {
            let deletions = workspace.voyages.filter { workspace.canUndoVoyageDeletion($0.id) }
            if !deletions.isEmpty {
              Section("Voyage deletion waiting to sync") {
                ForEach(deletions) { voyage in
                  VStack(alignment: .leading) {
                    Text(voyage.fields.title)
                    Button("Undo deletion", action: undo(voyage.id, account: workspace.account.id))
                      .accessibilityIdentifier("voyage.undo.\(voyage.id)")
                  }
                }
              }
            }
          }
          ForEach(voyages) { voyage in
            NavigationLink(value: SceneDestination.localVoyage(voyage.id)) {
              VStack(alignment: .leading, spacing: 8) {
                Text(voyage.fields.title).font(.headline)
                HStack {
                  VisibilityLabel(published: voyage.confirmedPublished)
                  Text(status(voyage)).foregroundStyle(.secondary)
                }.font(.caption)
                Text(voyage.updatedAt, style: .date).font(.caption).foregroundStyle(.secondary)
              }.padding(.vertical, 8)
            }.swipeActions {
              Button("Delete", role: .destructive, action: selection.confirm(voyage))
            }
          }
        }
        .searchable(text: $selection.search, prompt: "Search saved voyages")
        .refreshable(action: model.refreshOwnerList)
      }
    }
    .navigationTitle("My Voyages")
    .toolbar {
      Button("Create a voyage", systemImage: "plus", action: create)
    }
    .confirmationDialog(
      "Delete \(selection.deleting?.fields.title ?? "voyage") and its photos?",
      isPresented: confirmingDeletion,
      titleVisibility: .visible
    ) {
      Button(deletionTitle, role: .destructive, action: delete)
    } message: {
      Text(deletionMessage)
    }
    .task(refresh)
  }

  var visibilityOptions: ForEach<[String], String, Text> {
    ForEach(["All", "Drafts", "Public"], id: \.self) { Text($0) }
  }

  func refresh() async {
    if !AppBootstrap.isUITesting { await model.refreshOwnerList() }
  }

  func signIn() { router.showingSignIn = true }
  func continueDraft() { router.showingCreation = true }
  func create() { router.requestCreation(hasWorkspace: model.workspace != nil) }

  func undo(_ id: UUID, account: UUID) -> () -> Void {
    {
      Task {
        await model.perform {
          try await model.repository.undoVoyageDeletion(accountId: account, voyageId: id)
        }
      }
    }
  }

  var confirmingDeletion: Binding<Bool> {
    Binding(get: { selection.deleting != nil }, set: { if !$0 { selection.deleting = nil } })
  }

  var deletion: VoyageDeletion? {
    selection.deleting.map { VoyageDeletion(voyage: $0, workspace: model.workspace) }
  }

  var deletionTitle: String {
    deletion?.localOnly == true ? "Delete from this iPhone" : "Delete voyage and its photos"
  }

  var deletionMessage: String {
    if let deletion, deletion.localOnly, let workspace = model.workspace {
      let count = workspace.photos(for: deletion.id).filter { $0.serverId == nil }.count
      return
        "This removes \(count) unsynced photos and their local files after stopping queued uploads."
    }
    return
      "Website deletion remains pending until the server confirms it. Sources are kept while upload or deletion outcomes are uncertain."
  }

  func delete() {
    if let deletion, let account = model.activeAccountId {
      Task { await deletion.perform(account: account, model: model) }
    }
    selection.deleting = nil
  }

  var voyages: [LocalVoyage] {
    model.localVoyages.filter { voyage in
      (selection.search.isEmpty
        || voyage.fields.title.localizedCaseInsensitiveContains(selection.search))
        && (selection.filter == "All"
          || (selection.filter == "Public") == voyage.confirmedPublished)
    }
  }

  func status(_ voyage: LocalVoyage) -> String {
    if model.workspace?.operations.contains(where: {
      $0.voyageId == voyage.id && ![.applied, .canceled].contains($0.state)
    }) == true {
      return "Changes waiting to sync"
    }
    return voyage.serverId == nil ? "Saved on this iPhone" : "Uploaded"
  }
}

struct VoyageDeletion {
  let id: UUID
  let localOnly: Bool

  init(voyage: LocalVoyage, workspace: Workspace?) {
    id = voyage.id
    localOnly =
      voyage.serverId == nil
      && workspace?.operations.filter {
        $0.voyageId == voyage.id
      }.allSatisfy { $0.request == nil } == true
  }

  @MainActor
  func perform(account: UUID, model: AppModel) async {
    await model.perform {
      if localOnly {
        guard let discard = model.localDiscard else { throw FileVaultError.missingSource }
        try await discard.deleteLocalOnly(accountId: account, voyageId: id)
      } else {
        try await model.repository.deleteVoyage(accountId: account, voyageId: id)
      }
    }
  }
}
