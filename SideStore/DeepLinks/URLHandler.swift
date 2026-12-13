//  
//  URLHandler.swift
//  SideStore
//
//  Created by Magesh K on 2/7/26.
//  Copyright © 2026 SideStore. All rights reserved.

@preconcurrency import UIKit
import CryptoKit

@MainActor
class URLHandler {
    static let shared = URLHandler()
    
    private init() {}
    
    @discardableResult
    func handle(_ url: URL) -> Bool {
        debugLog("[URLHandler] handle(_:) called with URL: \(url.absoluteString)")
        if url.isFileURL {
            return FileImportHandler.shared.handle(fileURL: url)
        }
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            debugLog("[URLHandler] Failed to parse URLComponents for \(url)")
            return false
        }
        guard let host = components.host?.lowercased() else {
            debugLog("[URLHandler] Host is nil for \(url)")
            return false
        }
        debugLog("[URLHandler] Matched host: \(host), path: \(url.path.lowercased())")
        
        switch host {
        case "appbackupresponse":
            let result: Result<Void, Error>
            switch url.path.lowercased() {
            case "/success": 
                result = .success(())
            case "/failure":
                let queryItems = components.queryItems?.reduce(into: [String: String]()) { $0[$1.name] = $1.value } ?? [:]
                guard
                    let errorDomain = queryItems["errorDomain"],
                    let errorCodeString = queryItems["errorCode"], let errorCode = Int(errorCodeString),
                    let errorDescription = queryItems["errorDescription"]
                else { return false }
                
                let error = NSError(domain: errorDomain, code: errorCode, userInfo: [NSLocalizedDescriptionKey: errorDescription])
                result = .failure(error)
                
            default: 
                return false
            }
            
            Task {
                NotificationCenter.default.post(name: AppDelegate.appBackupDidFinish, object: nil, userInfo: [AppDelegate.appBackupResultKey: result])
            }
            return true
            
        case "install":
            let queryItems = components.queryItems?.reduce(into: [String: String]()) { $0[$1.name.lowercased()] = $1.value } ?? [:]
            guard let downloadURLString = queryItems["url"], let downloadURL = URL(string: downloadURLString) else { return false }
            // PadLink auto update: a "sig" signed by the laptop's key installs without the confirm dialog
            if let sig = queryItems["sig"] {
                Task { await PadLinkAutoInstall.run(downloadURL, signature: sig) }
                return true
            }
            
            Task {
                NotificationCenter.default.post(name: AppDelegate.importAppDeepLinkNotification, object: nil, userInfo: [AppDelegate.importAppDeepLinkURLKey: downloadURL])
            }
            return true
            
        case "source":
            let queryItems = components.queryItems?.reduce(into: [String: String]()) { $0[$1.name.lowercased()] = $1.value } ?? [:]
            guard let sourceURLString = queryItems["url"], let sourceURL = URL(string: sourceURLString) else { return false }
            
            Task {
                NotificationCenter.default.post(name: AppDelegate.addSourceDeepLinkNotification, object: nil, userInfo: [AppDelegate.addSourceDeepLinkURLKey: sourceURL])
            }
            return true
            
        case "pairing":
            let queryItems = components.queryItems?.reduce(into: [String: String]()) { $0[$1.name.lowercased()] = $1.value } ?? [:]
            guard let callbackTemplate = queryItems["urlname"]?.removingPercentEncoding ?? queryItems["urlName"]?.removingPercentEncoding else { return false }
            
            Task {
                ExportPairingFileHandler.handle(urlname: callbackTemplate)
            }
            return true
            
        case "certificate":
            let queryItems = components.queryItems?.reduce(into: [String: String]()) { $0[$1.name.lowercased()] = $1.value } ?? [:]
            guard let callbackTemplate = queryItems["callback_template"]?.removingPercentEncoding else { return false }
            
            Task {
                ExportCertificateDialog.present(callbackTemplate: callbackTemplate)
            }
            return true
            
        default:
            return false
        }
    }
}

/// PadLink fork: install an IPA signed with the owner's key, with no taps.
/// download (VPN off, so the LAN is reachable) -> verify -> VPN on -> install -> VPN off -> open the app.
@MainActor
enum PadLinkAutoInstall {
    private static let publicKey = "BK/+b21AcEKkRTDpZkYAFwn6i9Kz2BRJTMDMqffrc2IvGBn9+somlN8p8BLEPTHn7QErkOn63ES0FQRLTGMlIBE="
    private static var startedAt: Date?

    static func run(_ remote: URL, signature: String) async {
        // An install can hang and never report back (12-14: every later link was then silently ignored),
        // so "busy" expires and a newer link takes over.
        if let started = startedAt, Date().timeIntervalSince(started) < 90 {
            debugLog("[PadLinkAutoInstall] busy, ignoring link")
            return
        }
        let mine = Date()
        startedAt = mine
        defer { if startedAt == mine { startedAt = nil } }
        do {
            let (tmp, response) = try await download(remote)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw CocoaError(.fileReadUnknown) }
            guard let key = Data(base64Encoded: publicKey), let sig = Data(base64Encoded: signature),
                  try P256.Signing.PublicKey(x963Representation: key)
                    .isValidSignature(P256.Signing.ECDSASignature(rawRepresentation: sig), for: Data(contentsOf: tmp))
            else {
                debugLog("[PadLinkAutoInstall] signature mismatch, not installing")
                return
            }
            let ipa = FileManager.default.temporaryDirectory.appendingPathComponent("PadLinkAuto.ipa")
            try? FileManager.default.removeItem(at: ipa)
            try FileManager.default.moveItem(at: tmp, to: ipa)

            while !DatabaseManager.shared.isStarted { try await Task.sleep(nanoseconds: 500_000_000) }

            // iOS 17+ uses LocalDevVPN. Older devices use WireGuard + EMProxy, which can't be toggled by URL.
            var vpn = false
            if #available(iOS 17, *), UIApplication.shared.canOpenURL(URL(string: "localdevvpn://")!) {
                vpn = await UIApplication.shared.open(URL(string: "localdevvpn://enable?scheme=sidestore")!)
            }
            // give the tunnel (and a cold-launched minimuxer) time to come up
            try await Task.sleep(nanoseconds: 6_000_000_000)

            let root = UIApplication.shared.connectedScenes
                .compactMap { ($0 as? UIWindowScene)?.windows.first(where: { $0.isKeyWindow })?.rootViewController }.first
            var openURL: URL?
            var failure: Error?
            // a hung install also leaves its progress behind, which makes AppManager drop the new one
            AppManager.shared.dropPendingInstalls()
            await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                var finished = false
                _ = AppManager.shared.install(.url(ipa), presentingViewController: root) { result in
                    guard !finished else { return }
                    finished = true
                    switch result {
                    case .success(let app):
                        app.managedObjectContext?.performAndWait { openURL = app.openAppURL }
                    case .failure(let error):
                        failure = error
                    }
                    done.resume()
                }
            }
            // a newer link took over while this one hung: leave the VPN and the screen to it
            guard startedAt == mine else { return }
            if let failure { debugLog("[PadLinkAutoInstall] install failed: \(failure)") }

            if vpn {
                _ = await UIApplication.shared.open(URL(string: "localdevvpn://disable?scheme=sidestore")!)
                try await Task.sleep(nanoseconds: 2_000_000_000)
            }
            if let openURL { _ = await UIApplication.shared.open(openURL) }
            else if let failure, let root { ToastView(error: failure, opensLog: true).show(in: root) }
        } catch {
            debugLog("[PadLinkAutoInstall] \(error)")
        }
    }

    private static func download(_ url: URL) async throws -> (URL, URLResponse) {
        try await withCheckedThrowingContinuation { done in
            URLSession.shared.downloadTask(with: url) { file, response, error in
                guard let file, let response else { done.resume(throwing: error ?? URLError(.unknown)); return }
                // the system deletes the file when this handler returns
                let keep = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".ipa")
                do { try FileManager.default.moveItem(at: file, to: keep); done.resume(returning: (keep, response)) }
                catch { done.resume(throwing: error) }
            }.resume()
        }
    }
}
