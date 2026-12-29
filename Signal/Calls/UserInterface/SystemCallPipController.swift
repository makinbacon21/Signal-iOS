//
// Copyright 2026 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

import AVFoundation
import AVKit
import SignalServiceKit
import SignalUI
import UIKit

protocol SystemCallPipControllerDelegate: AnyObject {
    func systemCallPipControllerDidChangeActiveState(_ controller: SystemCallPipController)
    func systemCallPipControllerDidStop(_ controller: SystemCallPipController, shouldRestoreFullScreen: Bool)
}

/// Hosts the active call's video views inside iOS's native Picture-in-Picture window.
final class SystemCallPipVideoViewController: AVPictureInPictureVideoCallViewController {

    private enum AttachedMode: Equatable {
        case localOnly
        case remoteOnly
    }

    private var attachedMode: AttachedMode?
    private weak var attachedCallViewController: CallViewControllerWindowReference?

    override func viewDidLoad() {
        super.viewDidLoad()

        view.backgroundColor = .black
        view.clipsToBounds = true
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()

        guard let callViewController = attachedCallViewController else { return }

        if attachedMode == .localOnly {
            callViewController.localVideoViewReference.applyChangesToCallMemberViewAndVideoView { subview in
                if subview.superview === self.view {
                    subview.frame = self.view.bounds
                }
            }
        }
    }

    func attachViews(for callViewController: CallViewControllerWindowReference) {
        loadViewIfNeeded()

        if let previous = attachedCallViewController, previous !== callViewController {
            detachViews(for: previous)
        }

        attachedCallViewController = callViewController
        updateViews(for: callViewController)
    }

    func updateViews(for callViewController: CallViewControllerWindowReference) {
        guard attachedCallViewController === callViewController else { return }

        let targetMode: AttachedMode = callViewController.isJustMe ? .localOnly : .remoteOnly
        guard attachedMode != targetMode else { return }

        // Detach views from the previous mode if switching mid-PiP (e.g., when
        // another participant joins a group call while the local user was alone).
        detachViews(for: callViewController, keepReference: true)
        attachedMode = targetMode

        switch targetMode {
        case .localOnly:
            callViewController.localVideoViewReference.applyChangesToCallMemberViewAndVideoView { subview in
                subview.isHidden = false
                subview.layer.cornerRadius = 0
                self.view.addSubview(subview)
                subview.frame = self.view.bounds
            }
        case .remoteOnly:
            callViewController.remoteVideoViewReference.applyChangesToCallMemberViewAndVideoView { subview in
                subview.isHidden = false
                subview.layer.cornerRadius = 0
                self.view.addSubview(subview)
                subview.autoPinEdgesToSuperviewEdges()
            }
            callViewController.localVideoViewReference.applyChangesToCallMemberViewAndVideoView { subview in
                subview.isHidden = true
            }
        }
    }

    func detachViews(for callViewController: CallViewControllerWindowReference, keepReference: Bool = false) {
        callViewController.remoteVideoViewReference.applyChangesToCallMemberViewAndVideoView { subview in
            if subview.superview === self.view {
                subview.removeFromSuperview()
            }
        }
        callViewController.localVideoViewReference.applyChangesToCallMemberViewAndVideoView { subview in
            if subview.superview === self.view {
                subview.removeFromSuperview()
            }
        }
        attachedMode = nil
        if !keepReference {
            attachedCallViewController = nil
        }
    }
}

/// Manages native iOS system Picture-in-Picture (`AVPictureInPictureController`)
/// for active video calls when the user leaves Signal.
final class SystemCallPipController: NSObject {

    weak var delegate: SystemCallPipControllerDelegate?

    static var isSupported: Bool {
        AVPictureInPictureController.isPictureInPictureSupported()
    }

    /// Whether native system PiP is currently starting or active.
    private(set) var isPipActive: Bool = false

    private var pipController: AVPictureInPictureController?
    private var pipVideoCallViewController: SystemCallPipVideoViewController?
    private weak var currentCallViewController: CallViewControllerWindowReference?
    private weak var currentSourceView: UIView?
    private var isRestoringUI = false

    private static let captureConfigQueue = DispatchQueue(
        label: "org.signal.systemCallPip.captureConfig",
        qos: .userInitiated,
    )

    func configure(
        callViewController: CallViewControllerWindowReference,
        sourceView: UIView,
        isEligible: Bool,
    ) {
        guard Self.isSupported else { return }

        currentCallViewController = callViewController

        if isEligible, let captureSession = callViewController.activeCallCaptureSession {
            enableMultitaskingCameraAccessIfSupported(captureSession)
        }

        if let pipController, let pipVideoCallViewController {
            pipVideoCallViewController.preferredContentSize = callViewController.preferredSystemPipContentSize

            if currentSourceView !== sourceView {
                pipController.contentSource = AVPictureInPictureController.ContentSource(
                    activeVideoCallSourceView: sourceView,
                    contentViewController: pipVideoCallViewController,
                )
                currentSourceView = sourceView
            }

            pipController.canStartPictureInPictureAutomaticallyFromInline = isEligible

            if isPipActive {
                pipVideoCallViewController.updateViews(for: callViewController)
            }
            return
        }

        guard isEligible else { return }

        let videoCallVC = SystemCallPipVideoViewController()
        videoCallVC.preferredContentSize = callViewController.preferredSystemPipContentSize

        let contentSource = AVPictureInPictureController.ContentSource(
            activeVideoCallSourceView: sourceView,
            contentViewController: videoCallVC,
        )

        let controller = AVPictureInPictureController(contentSource: contentSource)
        controller.delegate = self
        controller.canStartPictureInPictureAutomaticallyFromInline = true

        pipVideoCallViewController = videoCallVC
        pipController = controller
        currentSourceView = sourceView
    }

    func startPipIfPossible() {
        guard
            let pipController,
            pipController.isPictureInPicturePossible,
            !pipController.isPictureInPictureActive
        else {
            return
        }
        pipController.startPictureInPicture()
    }

    func stopPipAndTearDown() {
        let wasActive = isPipActive

        if let pipController {
            pipController.canStartPictureInPictureAutomaticallyFromInline = false
            if pipController.isPictureInPictureActive {
                pipController.stopPictureInPicture()
            }
            pipController.delegate = nil
        }

        if let currentCallViewController {
            pipVideoCallViewController?.detachViews(for: currentCallViewController)
            if wasActive {
                currentCallViewController.didStopSystemPip(shouldReattachViews: false)
            }
        }

        pipController = nil
        pipVideoCallViewController = nil
        currentCallViewController = nil
        currentSourceView = nil
        isRestoringUI = false

        if wasActive {
            isPipActive = false
            delegate?.systemCallPipControllerDidChangeActiveState(self)
        }
    }

    private func enableMultitaskingCameraAccessIfSupported(_ captureSession: AVCaptureSession) {
        guard #available(iOS 16.0, *) else { return }
        guard captureSession.isMultitaskingCameraAccessSupported, !captureSession.isMultitaskingCameraAccessEnabled else {
            return
        }

        Self.captureConfigQueue.async {
            guard captureSession.isMultitaskingCameraAccessSupported, !captureSession.isMultitaskingCameraAccessEnabled else {
                return
            }
            captureSession.beginConfiguration()
            captureSession.isMultitaskingCameraAccessEnabled = true
            captureSession.commitConfiguration()
            Logger.info("Enabled multitasking camera access for system PiP.")
        }
    }
}

// MARK: - AVPictureInPictureControllerDelegate

extension SystemCallPipController: AVPictureInPictureControllerDelegate {

    func pictureInPictureControllerWillStartPictureInPicture(
        _ pictureInPictureController: AVPictureInPictureController,
    ) {
        Logger.info("System PiP will start.")
        isPipActive = true
        isRestoringUI = false

        if let callViewController = currentCallViewController, let pipVideoCallViewController {
            callViewController.willStartSystemPip()
            pipVideoCallViewController.preferredContentSize = callViewController.preferredSystemPipContentSize
            pipVideoCallViewController.attachViews(for: callViewController)
        }

        delegate?.systemCallPipControllerDidChangeActiveState(self)
    }

    func pictureInPictureControllerDidStartPictureInPicture(
        _ pictureInPictureController: AVPictureInPictureController,
    ) {
        Logger.info("System PiP did start.")
    }

    func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        failedToStartPictureInPictureWithError error: Error,
    ) {
        Logger.warn("System PiP failed to start: \(error)")
        isPipActive = false
        isRestoringUI = false

        if let callViewController = currentCallViewController {
            pipVideoCallViewController?.detachViews(for: callViewController)
        }

        delegate?.systemCallPipControllerDidStop(self, shouldRestoreFullScreen: false)
    }

    func pictureInPictureControllerWillStopPictureInPicture(
        _ pictureInPictureController: AVPictureInPictureController,
    ) {
        Logger.info("System PiP will stop.")
    }

    func pictureInPictureControllerDidStopPictureInPicture(
        _ pictureInPictureController: AVPictureInPictureController,
    ) {
        Logger.info("System PiP did stop.")
        isPipActive = false

        if isRestoringUI {
            isRestoringUI = false
            return
        }

        if let callViewController = currentCallViewController {
            pipVideoCallViewController?.detachViews(for: callViewController)
        }

        delegate?.systemCallPipControllerDidStop(self, shouldRestoreFullScreen: false)
    }

    func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void,
    ) {
        Logger.info("System PiP restoring user interface.")
        isRestoringUI = true
        isPipActive = false

        if let callViewController = currentCallViewController {
            pipVideoCallViewController?.detachViews(for: callViewController)
        }

        delegate?.systemCallPipControllerDidStop(self, shouldRestoreFullScreen: true)
        completionHandler(true)
    }
}
