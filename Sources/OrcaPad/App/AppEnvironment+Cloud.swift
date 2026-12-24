// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 OrcaPad contributors

import Foundation
import OrcaBridge

/// Orca Cloud presets: which folder is shown, the download of the account's
/// profiles (desktop GUI_App::on_user_login_handle + reload_settings), and
/// the upload of what was changed here (GUI_App::sync_preset). Unlike
/// desktop, nothing is uploaded or deleted in the account by itself: the
/// user starts it.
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
    /// `take` settles conflicts with the cloud's version.
    func syncCloudPresets(taking take: [EnginePresets.CloudPullReport.Profile] = []) async {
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
        switch await presets.applyCloudPull(body, taking: take) {
        case .success(let report):
            cloud.finishSync(report)
            cloud.setPending(await presets.cloudPending(), conflicts: report.conflicts)
            if let volume = presets.printVolume {
                await document.syncBed(volume)
            }
        case .failure(let failure):
            cloud.failSync(failure.localizedDescription)
        }
    }

    /// Presets saved or deleted since the list was made.
    func refreshCloudPending() async {
        guard cloud.isSignedIn, cloud.sync != .working else { return }
        cloud.setPending(await presets.cloudPending())
    }

    /// Uploads one changed preset. A version in the cloud this change did
    /// not start from is only replaced when `force` says so.
    func uploadPreset(_ upload: EnginePresets.CloudUpload, force: Bool = false) async {
        guard cloud.uploads[upload.id] != .working else { return }
        cloud.setUpload(.working, for: upload.id)
        do {
            switch try await cloud.push(upload, force: force) {
            case .accepted(let time):
                if let problem = await presets.cloudPushed(upload, updatedTime: time) {
                    cloud.setUpload(.failed(problem), for: upload.id)
                } else {
                    cloud.setUpload(nil, for: upload.id)
                    status.report(.cloud, "Orca Cloud: \(upload.name) uploaded")
                }
            case .conflict:
                cloud.setUpload(.conflict, for: upload.id)
            case .deletedInCloud:
                cloud.setUpload(.deletedInCloud, for: upload.id)
            }
        } catch {
            cloud.setUpload(.failed(error.localizedDescription), for: upload.id)
        }
    }

    /// Everything that is waiting and has no open question.
    func uploadAllPresets() async {
        for upload in cloud.pending {
            switch cloud.uploads[upload.id] {
            case .conflict, .deletedInCloud, .working: continue
            case .failed, nil: await uploadPreset(upload)
            }
        }
        await refreshCloudPending()
    }

    /// Deletes a user preset here and, when asked, its copy in the account.
    /// The cloud goes first: a copy left there would come back.
    func deletePreset(kind: PresetKind, name: String, cloudID: String) async {
        if !cloudID.isEmpty {
            do {
                try await cloud.deleteProfile(id: cloudID)
            } catch {
                status.report(.cloud, failure: .wrap(error, operation: "delete \(name) in Orca Cloud"))
                return
            }
        }
        await presets.deleteUserPreset(kind: kind, name: name)
        await refreshCloudPending()
    }
}
