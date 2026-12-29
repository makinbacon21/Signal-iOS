//
// Copyright 2026 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

import AVFoundation
import AVKit
import LibSignalClient
import SignalServiceKit
import XCTest

@testable import Signal

final class SystemCallPipControllerTests: XCTestCase {

    private final class MockCallViewControllerReference: CallViewControllerWindowReference {
        let localVideoViewReference = CallMemberView(type: .local)
        let remoteVideoViewReference = CallMemberView(type: .remoteInGroup(.speaker))
        let remoteVideoAddress = SignalServiceAddress(Aci.randomForTesting())
        var isJustMe: Bool = false
        var isEligibleForSystemPip: Bool = true
        var preferredSystemPipContentSize: CGSize = CGSize(width: 90, height: 160)
        var activeCallCaptureSession: AVCaptureSession?
        var view: UIView! = UIView(frame: CGRect(x: 0, y: 0, width: 390, height: 844))

        var willStartSystemPipCount = 0
        var didStopSystemPipCalls: [Bool] = []

        func minimizeIfNeeded() {}
        func returnFromPip(pipWindow: UIWindow) {}
        func willMoveToPip(pipWindow: UIWindow) {}

        func willStartSystemPip() {
            willStartSystemPipCount += 1
        }

        func didStopSystemPip(shouldReattachViews: Bool) {
            didStopSystemPipCalls.append(shouldReattachViews)
        }
    }

    private final class MockPipDelegate: SystemCallPipControllerDelegate {
        var didChangeActiveStateCount = 0
        var didStopCalls: [Bool] = []

        func systemCallPipControllerDidChangeActiveState(_ controller: SystemCallPipController) {
            didChangeActiveStateCount += 1
        }

        func systemCallPipControllerDidStop(_ controller: SystemCallPipController, shouldRestoreFullScreen: Bool) {
            didStopCalls.append(shouldRestoreFullScreen)
        }
    }

    // MARK: - SystemCallPipVideoViewController Tests

    @MainActor
    func testAttachRemoteViewsWhenNotJustMe() {
        let pipVC = SystemCallPipVideoViewController()
        pipVC.view.frame = CGRect(x: 0, y: 0, width: 90, height: 160)
        let callVC = MockCallViewControllerReference()
        callVC.isJustMe = false

        pipVC.attachViews(for: callVC)

        XCTAssertTrue(callVC.remoteVideoViewReference.superview === pipVC.view)
        XCTAssertTrue(callVC.remoteVideoViewReference.associatedCallMemberVideoView?.superview === pipVC.view)
        XCTAssertFalse(callVC.remoteVideoViewReference.isHidden)
        XCTAssertTrue(callVC.localVideoViewReference.isHidden)
        XCTAssertFalse(callVC.localVideoViewReference.superview === pipVC.view)
    }

    @MainActor
    func testAttachLocalViewsWhenJustMe() {
        let pipVC = SystemCallPipVideoViewController()
        pipVC.view.frame = CGRect(x: 0, y: 0, width: 90, height: 160)
        let callVC = MockCallViewControllerReference()
        callVC.isJustMe = true

        pipVC.attachViews(for: callVC)

        XCTAssertTrue(callVC.localVideoViewReference.superview === pipVC.view)
        XCTAssertTrue(callVC.localVideoViewReference.associatedCallMemberVideoView?.superview === pipVC.view)
        XCTAssertFalse(callVC.localVideoViewReference.isHidden)
        XCTAssertEqual(callVC.localVideoViewReference.frame, pipVC.view.bounds)
        XCTAssertFalse(callVC.remoteVideoViewReference.superview === pipVC.view)
    }

    @MainActor
    func testUpdateViewsSwitchesBetweenLocalAndRemote() {
        let pipVC = SystemCallPipVideoViewController()
        pipVC.view.frame = CGRect(x: 0, y: 0, width: 90, height: 160)
        let callVC = MockCallViewControllerReference()
        callVC.isJustMe = true

        pipVC.attachViews(for: callVC)
        XCTAssertTrue(callVC.localVideoViewReference.superview === pipVC.view)
        XCTAssertFalse(callVC.remoteVideoViewReference.superview === pipVC.view)

        // Another participant joins the call while in PiP.
        callVC.isJustMe = false
        pipVC.updateViews(for: callVC)

        XCTAssertTrue(callVC.remoteVideoViewReference.superview === pipVC.view)
        XCTAssertFalse(callVC.localVideoViewReference.superview === pipVC.view)
        XCTAssertTrue(callVC.localVideoViewReference.isHidden)
    }

    @MainActor
    func testDetachViewsOnlyRemovesViewsOwnedByPip() {
        let pipVC = SystemCallPipVideoViewController()
        pipVC.view.frame = CGRect(x: 0, y: 0, width: 90, height: 160)
        let otherContainer = UIView(frame: CGRect(x: 0, y: 0, width: 200, height: 200))
        let callVC = MockCallViewControllerReference()
        callVC.isJustMe = false

        pipVC.attachViews(for: callVC)
        // Simulate local view being owned elsewhere.
        otherContainer.addSubview(callVC.localVideoViewReference)

        pipVC.detachViews(for: callVC)

        XCTAssertNil(callVC.remoteVideoViewReference.superview)
        XCTAssertNil(callVC.remoteVideoViewReference.associatedCallMemberVideoView?.superview)
        XCTAssertTrue(callVC.localVideoViewReference.superview === otherContainer)
    }

    // MARK: - SystemCallPipController Lifecycle Tests

    @MainActor
    func testStopPipAndTearDownWhenInactive() {
        let controller = SystemCallPipController()
        let delegate = MockPipDelegate()
        controller.delegate = delegate

        controller.stopPipAndTearDown()

        XCTAssertFalse(controller.isPipActive)
        XCTAssertEqual(delegate.didChangeActiveStateCount, 0)
        XCTAssertTrue(delegate.didStopCalls.isEmpty)
    }

    @MainActor
    func testDelegateCallbacksStartAndStop() throws {
        try XCTSkipUnless(
            SystemCallPipController.isSupported,
            "AVPictureInPictureController is not supported in this test environment.",
        )

        let controller = SystemCallPipController()
        let delegate = MockPipDelegate()
        controller.delegate = delegate

        let callVC = MockCallViewControllerReference()
        let sourceView = UIView(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        controller.configure(callViewController: callVC, sourceView: sourceView, isEligible: true)

        let dummyPipController = AVPictureInPictureController(
            contentSource: AVPictureInPictureController.ContentSource(
                activeVideoCallSourceView: sourceView,
                contentViewController: AVPictureInPictureVideoCallViewController(),
            ),
        )

        controller.pictureInPictureControllerWillStartPictureInPicture(dummyPipController)
        XCTAssertTrue(controller.isPipActive)
        XCTAssertEqual(callVC.willStartSystemPipCount, 1)
        XCTAssertEqual(delegate.didChangeActiveStateCount, 1)

        controller.pictureInPictureControllerDidStopPictureInPicture(dummyPipController)
        XCTAssertFalse(controller.isPipActive)
        XCTAssertEqual(delegate.didStopCalls, [false])
    }

    @MainActor
    func testDelegateRestoreDoesNotDoubleNotifyOnDidStop() throws {
        try XCTSkipUnless(
            SystemCallPipController.isSupported,
            "AVPictureInPictureController is not supported in this test environment.",
        )

        let controller = SystemCallPipController()
        let delegate = MockPipDelegate()
        controller.delegate = delegate

        let callVC = MockCallViewControllerReference()
        let sourceView = UIView(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        controller.configure(callViewController: callVC, sourceView: sourceView, isEligible: true)

        let dummyPipController = AVPictureInPictureController(
            contentSource: AVPictureInPictureController.ContentSource(
                activeVideoCallSourceView: sourceView,
                contentViewController: AVPictureInPictureVideoCallViewController(),
            ),
        )

        controller.pictureInPictureControllerWillStartPictureInPicture(dummyPipController)
        XCTAssertTrue(controller.isPipActive)

        var completionCalledWith: Bool?
        controller.pictureInPictureController(
            dummyPipController,
            restoreUserInterfaceForPictureInPictureStopWithCompletionHandler: { restored in
                completionCalledWith = restored
            },
        )
        XCTAssertEqual(completionCalledWith, true)
        XCTAssertFalse(controller.isPipActive)
        XCTAssertEqual(delegate.didStopCalls, [true])

        // System subsequently calls didStopPictureInPicture; delegate should not be called again.
        controller.pictureInPictureControllerDidStopPictureInPicture(dummyPipController)
        XCTAssertEqual(delegate.didStopCalls, [true])
    }
}
