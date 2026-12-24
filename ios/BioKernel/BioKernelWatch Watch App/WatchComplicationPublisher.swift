//
//  WatchComplicationPublisher.swift
//  BioKernelWatch Watch App
//
//  Leaves the reading the glucose page is showing where the complication can
//  read it, and asks the watch face to redraw when it changes
//  (dev/backlog/direct-g7-watch.md sections 4.6 and 9).
//

import Foundation
import WidgetKit

@MainActor
final class WatchComplicationPublisher {
    private let log: WatchSensorLog
    /// What the shared keychain item holds. Read back at launch so the
    /// relaunches watchOS makes between two readings do not each spend a
    /// reload.
    private var published: WatchComplicationSnapshot?
    private var reportedFailure = false

    init(log: WatchSensorLog) {
        self.log = log
        published = WatchComplicationStore.load()
    }

    /// nil when there is no reading to show at all.
    func publish(_ snapshot: WatchComplicationSnapshot?) {
        guard snapshot != published else { return }
        guard WatchComplicationStore.save(snapshot) else {
            // Most likely the shared keychain group is missing from the
            // entitlements or the Info.plist. Said once: this runs on every
            // reading.
            if !reportedFailure {
                reportedFailure = true
                log.log("Complication: could not save the snapshot for the watch face")
            }
            return
        }
        published = snapshot
        reloadIfOnAFace()
    }

    /// Reloads are budgeted by watchOS, so none is spent unless the
    /// complication is on a face.
    private func reloadIfOnAFace() {
        let log = self.log
        let kind = WatchComplicationStore.widgetKind
        WidgetCenter.shared.getCurrentConfigurations { result in
            guard case .success(let widgets) = result, widgets.contains(where: { $0.kind == kind }) else { return }
            WidgetCenter.shared.reloadTimelines(ofKind: kind)
            log.log("Complication: asked the face to reload")
        }
    }
}
