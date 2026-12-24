/*
See the LICENSE.txt file for this sample’s licensing information.

Abstract:
Implements the WCSessionDelegate methods.
*/

import Foundation
import WatchConnectivity

// Custom notifications happen when Watch Connectivity activation or reachability status changes,
// or when receiving or sending data. Clients observe these notifications to update the UI.
//
extension Notification.Name {
    static let dataDidFlow = Notification.Name("DataDidFlow")
    static let activationDidComplete = Notification.Name("ActivationDidComplete")
    static let reachabilityDidChange = Notification.Name("ReachabilityDidChange")
}

// Implement WCSessionDelegate methods to receive Watch Connectivity data and notify clients.
// Handle WCSession status changes.
//

@MainActor
public protocol SessionUpdateDelegate: AnyObject {
    func contextDidUpdate(_ context: BioKernelState)
}

/// Hears what the phone says about the watch reading the CGM itself. Apart
/// from `SessionUpdateDelegate` because that one's state is persisted to disk
/// and this one carries the sensor's pairing code.
@MainActor
protocol SensorShareUpdateDelegate: AnyObject {
    func sensorShareDidUpdate(_ share: WatchSensorShare)
}

class SessionDelegator: NSObject, WCSessionDelegate {
    weak var delegate: SessionUpdateDelegate?
    weak var sensorShareDelegate: SensorShareUpdateDelegate?
    
    // Monitor WCSession activation state changes.
    //
    func session(_ session: WCSession, activationDidCompleteWith activationState: WCSessionActivationState, error: Error?) {
        postNotificationOnMainQueueAsync(name: .activationDidComplete)
    }
    
    // Monitor WCSession reachability state changes.
    //
    func sessionReachabilityDidChange(_ session: WCSession) {
        postNotificationOnMainQueueAsync(name: .reachabilityDidChange)
    }
    
    // Did receive an app context.
    //
    func session(_ session: WCSession, didReceiveApplicationContext applicationContext: [String: Any]) {
        var commandStatus = CommandStatus(command: .updateAppContext, phrase: .received)
        do {
            commandStatus.bioKernelState = try BioKernelState(applicationContext)
        } catch {
            assertionFailure("Error parsing app context: \(error)")
        }
        // Parsed on its own, so a context the state parser rejects still
        // tells the watch whether to keep reading the sensor.
        commandStatus.sensorShare = WatchSensorShare(applicationContext)
        postNotificationOnMainQueueAsync(name: .dataDidFlow, object: commandStatus)
    }
    
    // Did receive a file. The only one either side sends is the watch's
    // sensor log, to the phone.
    //
    func session(_ session: WCSession, didReceive file: WCSessionFile) {
        #if os(iOS)
        WatchSensorLogTransfer.receive(fileAt: file.fileURL, metadata: file.metadata)
        #endif
    }

    // Did finish a file transfer. The watch sends a snapshot copy of its log,
    // which has done its job either way.
    //
    func session(_ session: WCSession, didFinish fileTransfer: WCSessionFileTransfer, error: Error?) {
        if let error {
            print("WC: file transfer failed: \(error)")
        }
        if fileTransfer.file.metadata?[WatchSensorLogTransfer.metadataKey] as? Bool == true {
            try? FileManager.default.removeItem(at: fileTransfer.file.fileURL)
        }
    }

    // WCSessionDelegate methods for iOS only.
    //
    #if os(iOS)
    func sessionDidBecomeInactive(_ session: WCSession) {
        print("\(#function): activationState = \(session.activationState.rawValue)")
    }
    
    func sessionDidDeactivate(_ session: WCSession) {
        // Activate the new session after having switched to a new watch.
        session.activate()
    }
    
    func sessionWatchStateDidChange(_ session: WCSession) {
        print("\(#function): activationState = \(session.activationState.rawValue)")
    }
    #endif
    
    // Post a notification on the main thread asynchronously.
    //
    private func postNotificationOnMainQueueAsync(name: NSNotification.Name, object: CommandStatus? = nil) {
        DispatchQueue.main.async { [weak self] in
            print("WC: postNotification2 name: \(name) object: \(String(describing: object))")
            if let errorMessage = object?.errorMessage {
                print("WC:     errorMessage: \(errorMessage)")
            }
            
            print("WC: Checking context")
            if let sensorShare = object?.sensorShare, name == .dataDidFlow {
                self?.sensorShareDelegate?.sensorShareDidUpdate(sensorShare)
            }
            if let bioKernelState = object?.bioKernelState, name == .dataDidFlow {
                print("WC: sending context")
                self?.delegate?.contextDidUpdate(bioKernelState)
            }
            print("WC: Done with context update")
        }
    }
}
