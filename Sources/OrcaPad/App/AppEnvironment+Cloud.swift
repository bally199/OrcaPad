// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 OrcaPad contributors

import Foundation
import OrcaBridge

/// Orca Cloud presets: which folder is shown, and the download of the
/// account's profiles (desktop GUI_App::on_user_login_handle +
/// reload_settings, download side only).
extension AppEnvironment {
    /// The preset folder of `account`: its id, or "" (the signed-out
    /// folder) when signed out or when the id cannot name a folder.
    func cloudPresetFolder(for account: OrcaCloudAccount?) -> String {
        guard let account, EnginePresets.isValidAccountID(account.userID) else { return "" }
        return account.userID
    }

    /// Sign-in, sign-out, or a session the server ended.
    func cloudAccountChanged(_ account: OrcaCloudAccount?) async {
        guard let account else {
            _ = await showPresetFolder("")
            return
        }
        guard EnginePresets.isValidAccountID(account.userID) else {
            cloud.failSync(
                "this account's id cannot be used as a folder name, so its presets cannot be kept on this device")
            return
        }
        await syncCloudPresets()
    }

    /// Shows the presets of `folder`; false when the switch did not happen
    /// (presets busy, a slice running, or an engine failure).
    private func showPresetFolder(_ folder: String) async -> Bool {
        if presets.accountID == folder { return true }
        if let reason = await presets.applyAccount(folder) {
            status.report(.cloud, "Orca Cloud: presets not switched — \(reason)")
            return false
        }
        // The plate grid derives from the selected machine's bed.
        if let volume = presets.printVolume {
            await document.syncBed(volume)
        }
        return true
    }

    /// Downloads the account's profiles and applies them as desktop does.
    /// Runs after sign-in, at launch while signed in, and from "Sync now".
    func syncCloudPresets() async {
        guard let account = cloud.account else { return }
        let folder = cloudPresetFolder(for: account)
        guard !folder.isEmpty else { return }
        guard cloud.beginSync() else { return }
        guard await showPresetFolder(folder) else {
            cloud.failSync(
                "your account's presets could not be shown because the app was busy; try Sync now again")
            return
        }
        let body: String
        do {
            body = try await cloud.pullProfiles()
        } catch {
            cloud.failSync(error.localizedDescription)
            return
        }
        // The session may have ended while the request was out.
        guard cloud.account?.userID == account.userID, presets.accountID == folder else {
            cloud.failSync("the account changed while its presets were downloading")
            return
        }
        switch await presets.applyCloudPull(body) {
        case .success(let report):
            cloud.finishSync(report)
            if let volume = presets.printVolume {
                await document.syncBed(volume)
            }
        case .failure(let failure):
            cloud.failSync(failure.localizedDescription)
        }
    }
}
