import Foundation

enum StorageKeys {
    static let selectedProjectID = "selectedProjectID"
    static let expandedProjectIDs = "expandedProjectIDs"
    static let hasCompletedOnboarding = "hasCompletedOnboarding"
    static let terminalFontFamily = "terminalFontFamily"
    static let terminalFontSize = "terminalFontSize"
    static let worktreeRoot = "worktreeRoot"
    static let migratedToProjectNaming = "migratedToProjectNaming"
    static let isSidebarVisible = "isSidebarVisible"
    static let projectOrder = "projectOrder"
    static let projectGroups = "projectGroups"
    static let keepsShellsRunning = "keepsShellsRunning"
    /// Per server, whether shells may be kept there (`RemoteSessions.Answer`).
    static let remoteHolderAnswers = "remoteHolderAnswers"
    /// The ssh that kept tabs run. Only the end-to-end test sets it.
    static let sshExecutable = "sshExecutable"
}
