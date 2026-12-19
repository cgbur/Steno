import SwiftUI
import UniformTypeIdentifiers

// A workspace is one relay and its own Google audience. A code only admits a
// member to that relay. It can never supply a URL to receive an ID token.
struct WorkspaceProfile: Codable, Identifiable {
  let name: String
  let config: PilotConfig
  var id: String { config.api }
}

struct WorkspaceDirectory {
  enum Problem: LocalizedError {
    case invalid, duplicate, audience
    var errorDescription: String? {
      switch self {
      case .invalid: "Choose a Steno workspace file from the workspace owner."
      case .duplicate: "That workspace or name is already in your list."
      case .audience: "This Google client belongs to another workspace."
      }
    }
  }
  private(set) var profiles: [WorkspaceProfile] = []
  private(set) var selected: WorkspaceProfile?
  private let folder: URL
  private let defaults: UserDefaults
  private(set) var local: Bool
  private static let last = "workspace.lastSelected"
  private static let offline = "workspace.openLocal"

  init(seed: PilotConfig?, folder: URL, defaults: UserDefaults, setup: Bool = false) {
    self.folder = folder
    self.defaults = defaults
    local = !setup && defaults.bool(forKey: Self.offline)
    if let seed { profiles.append(.init(name:"Steno Pilot",config:seed)) }
    let files = (try? FileManager.default.contentsOfDirectory(at:folder,includingPropertiesForKeys:nil)) ?? []
    for file in files.sorted(by:{ $0.path < $1.path }) where file.pathExtension == "json" {
      guard let data = try? Data(contentsOf:file), data.count <= 16384,
            let profile = try? JSONDecoder().decode(WorkspaceProfile.self,from:data),
            file.lastPathComponent == profile.id + ".json",
            (try? validate(profile)) != nil else { continue }
      profiles.append(profile)
    }
    if profiles.isEmpty { local = true }
    let last = setup ? nil : defaults.string(forKey:Self.last)
    selected = profiles.first { $0.id == last } ?? profiles.first
  }

  static func load() -> Self {
    #if STENO_UI_CHECK
    return Self(seed:PilotConfig.current,folder:FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString),
                defaults:UserDefaults(suiteName:UUID().uuidString)!)
    #else
    let folder = URL.applicationSupportDirectory.appendingPathComponent((Bundle.main.bundleIdentifier ?? "local.steno.mac"))
      .appendingPathComponent("Workspaces")
    return Self(seed:PilotConfig.current,folder:folder,defaults:.standard,setup:CommandLine.arguments.contains("--setup-workspace"))
    #endif
  }

  private func validate(_ profile: WorkspaceProfile) throws {
    guard profile.config.valid, (1...40).contains(profile.name.count),
          !profile.name.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else { throw Problem.invalid }
    guard !profiles.contains(where:{ $0.id == profile.id || $0.name.caseInsensitiveCompare(profile.name) == .orderedSame }) else { throw Problem.duplicate }
    guard !profiles.contains(where:{ $0.config.installed.client_id == profile.config.installed.client_id }) else { throw Problem.audience }
  }

  mutating func add(_ profile: WorkspaceProfile) throws {
    try validate(profile)
    try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
    let file = folder.appendingPathComponent(profile.id + ".json")
    try JSONEncoder().encode(profile).write(to:file,options:.withoutOverwriting)
    try FileManager.default.setAttributes([.posixPermissions:0o600],ofItemAtPath:file.path)
    profiles.append(profile)
  }

  mutating func select(_ profile: WorkspaceProfile) {
    guard let known = profiles.first(where:{ $0.id == profile.id }) else { return }
    selected = known
    defaults.set(known.id,forKey:Self.last)
    local = false
    defaults.set(false,forKey:Self.offline)
  }
  mutating func useLocally() {
    local = true
    defaults.set(true,forKey:Self.offline)
  }
}

struct WorkspacePicker: View {
  let directory: WorkspaceDirectory
  let connected: Bool
  let locked: Bool
  let choose: (WorkspaceProfile) -> Void
  let initialInvite: String
  let review: (WorkspaceProfile, WorkspaceInvite) -> Void
  @ViewState private var pasted = ""
  let add: (WorkspaceProfile) throws -> Void
  @ViewState private var incoming: PilotConfig?
  @ViewState private var name = ""
  @ViewState private var problem = ""
  @Environment(\.dismiss) private var dismiss

  private func loadProfile() {
    let panel = NSOpenPanel()
    panel.allowedContentTypes = [.json]
    panel.prompt = "Review workspace"
    panel.message = "Choose the workspace file supplied by a trusted administrator."
    guard panel.runModal() == .OK, let file = panel.url else { return }
    problem = ""
    guard let data = try? Data(contentsOf:file,options:.mappedIfSafe),
          let config = PilotConfig.parse(data) else {
      problem = WorkspaceDirectory.Problem.invalid.localizedDescription
      return
    }
    incoming = config
    name = ""
  }
  var body: some View {
    VStack(alignment:.leading,spacing:16) {
      HStack {
        Text(incoming == nil ? "Workspaces" : "Add workspace").font(.system(size:26,weight:.medium,design:.serif))
        Spacer()
        Button { dismiss() } label: { Image(systemName:"xmark.circle.fill").foregroundStyle(.secondary) }
          .buttonStyle(.plain).keyboardShortcut(.cancelAction).accessibilityLabel("Close")
      }
      if let config = incoming {
        TextField("Workspace name",text:$name).textFieldStyle(.roundedBorder)
        Text(config.endpoint.host ?? "").foregroundStyle(.secondary).font(.callout).textSelection(.enabled)
        Text("Sign in only if you trust this server. It will receive your Google identity token.").fixedSize(horizontal:false,vertical:true)
        HStack {
          Button("Back") { incoming = nil; problem = "" }.buttonStyle(.plain)
          Spacer()
          Button("Add workspace") {
            do {
              try add(.init(name:name.trimmingCharacters(in:.whitespacesAndNewlines),config:config))
              dismiss()
            } catch { problem = error.localizedDescription }
          }.buttonStyle(InkAction()).disabled(locked || name.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty)
        }
      } else {
        if !directory.profiles.isEmpty {
          ScrollView {
            VStack(spacing:4) {
              ForEach(directory.profiles) { profile in
                let current = profile.id == directory.selected?.id
                Button {
                  choose(profile)
                  dismiss()
                } label: {
                  HStack(spacing:12) {
                    Image(systemName:"person.2.fill").foregroundStyle(.secondary)
                    VStack(alignment:.leading,spacing:3) {
                      Text(profile.name).font(.headline)
                      Text(profile.config.endpoint.host ?? "").font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if current { Image(systemName:"checkmark").accessibilityLabel("Selected") }
                  }.padding(10).contentShape(Rectangle())
                    .background(.primary.opacity(current ? 0.06 : 0),in:RoundedRectangle(cornerRadius:10))
                }.buttonStyle(.plain).disabled(locked && !current)
              }
            }
          }.frame(height:min(260,CGFloat(directory.profiles.count)*62))
        }
        if !locked {
          Divider()
          HStack {
            SecureField("Paste an invite link",text:$pasted).textFieldStyle(.roundedBorder)
            Button("Review") {
              guard let invite = WorkspaceInvite(pasted),
                    let profile = directory.profiles.first(where:{ $0.id == invite.api }) else {
                problem = "Check the link or add its workspace file first."
                return
              }
              guard !connected || profile.id != directory.selected?.id else {
                problem = "You’re already connected to this workspace."
                return
              }
              review(profile,invite)
              dismiss()
            }.disabled(pasted.isEmpty)
          }
        }
        if locked { Text("Finish the current activity to switch workspaces.").foregroundStyle(.secondary) }
        else if connected { Text("Switching disconnects the current workspace.").foregroundStyle(.secondary) }
        Button(action:loadProfile) { Label("Add workspace from file…",systemImage:"plus") }
          .buttonStyle(.plain).disabled(locked)
      }
      if !problem.isEmpty { Text(problem).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true) }
    }.padding(24).frame(width:430).onAppear { pasted = initialInvite }
  }
}

struct WorkspaceInvite: Equatable {
  let api: String
  let code: String
  var link: String { "steno://join/\(api)#\(code)" }
  init(api:String,code:String) { self.api = api; self.code = code }
  init?(_ raw:String) {
    let value = raw.trimmingCharacters(in:.whitespacesAndNewlines)
    guard value.utf8.count == 88,
          value.range(of:"^steno://join/[a-z0-9]{10}#[a-f0-9]{64}$",options:.regularExpression) != nil else { return nil }
    self.init(api:String(value.dropFirst(13).prefix(10)),code:String(value.suffix(64)))
  }
}

enum BuildFeatures {
  #if STENO_UI_CHECK
  static var examples = true
  #elseif STENO_EXAMPLES
  static let examples = true
  #else
  static let examples = false
  #endif
  static var demoLaunch:Bool {
    examples && CommandLine.arguments.contains { ["--demo","--pair-demo","--mailbox-demo"].contains($0) }
  }
}
