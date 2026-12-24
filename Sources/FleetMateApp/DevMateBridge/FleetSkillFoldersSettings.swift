import DevMateCore
import DevMateUI
import SwiftUI

/// Settings ▸ Skills: folders of skills, hooks and standards the Skills list
/// reads besides the tracked repositories, the agents hub and this Mac's own.
struct FleetSkillFoldersSettings: View {
    @EnvironmentObject private var appState: AppState

    var body: some View {
        SkillFoldersSettingsView(folders: Binding(
            get: { FleetDevMate.skillFolderStore.load() },
            set: { folders in
                FleetDevMate.skillFolderStore.save(folders)
                let devMate = appState.devMate
                devMate.development.extraSkillFolders = devMate.skillFolders()
            }))
    }
}
