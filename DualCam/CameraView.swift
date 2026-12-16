// SPDX-License-Identifier: GPL-3.0-only
//
//  DualCameraTool.swift
//  In-app front + rear simultaneous video recording.
//
//  The stock Camera app's Dual Capture is device-gated to iPhone 17 and
//  later: on an iPhone 16 Pro Max (iOS 27.0.1) the CAMUserPreference and
//  candidate CAMFeatureDevelopment keys persist in com.apple.camera.plist
//  after a reboot, yet no Dual Capture entry appears. The hardware itself
//  has supported multi-camera capture since the A12, so this tool records
//  both cameras directly with AVCaptureMultiCamSession instead of trying
//  to unlock the stock Camera UI. Front and rear are saved as two separate
//  videos in Photos (audio is recorded on the rear video).
//

import AudioToolbox
import AVFoundation
import AVKit
import Photos
import PhotosUI
import SwiftUI
import UIKit

func L(_ key: String) -> String { NSLocalizedString(key, comment: "") }

// Not @MainActor: session configuration runs on a dedicated queue and must
// not touch main-actor-isolated state from there (that traps on iOS 27).
// Published properties are only mutated on the main queue via `onMain`.
final class DualCameraModel: NSObject, ObservableObject, @unchecked Sendable {
    @Published var isRecording = false
    @Published var isReady = false
    @Published var errorMessage: String?
    @Published var savedMessage = false
    @Published var mainIsBack = true
    @Published var isComposing = false
    @Published var thumbnail: UIImage?
    @Published var debugInfo = ""

    let session = AVCaptureMultiCamSession()
    let singleSession = AVCaptureSession()
    var activeSession: AVCaptureSession {
        singleBackOnly ? singleSession : session
    }
    let backPreviewLayer = AVCaptureVideoPreviewLayer()
    let frontPreviewLayer = AVCaptureVideoPreviewLayer()

    private let sessionQueue = DispatchQueue(label: "dualcam.session")
    private let backOutput = AVCaptureMovieFileOutput()
    private let frontOutput = AVCaptureMovieFileOutput()
    private let backPhotoOutput = AVCapturePhotoOutput()
    private let frontPhotoOutput = AVCapturePhotoOutput()
    private var photoImages: [Bool: UIImage] = [:]
    private var pendingLiveURL: URL?
    private var fakeLiveMovieURL: URL?
    private var fakeLiveDone = false
    private var fakeLiveDelegate: FakeLiveDelegate?
    private var dualFakeURLs: [Bool: URL] = [:]
    private var dualFakeDone = 0
    private var dualFakeDelegates: [FakeLiveDelegate] = []
    private var photoMainIsBack = true
    var flashOn = false
    var pipEnabled = false
    var targetMaxDimension: Int32 = 1920
    var targetFPS: Double = 30
    var backLensType: AVCaptureDevice.DeviceType = .builtInWideAngleCamera
    var slowMotion = false
    var currentZoom: CGFloat = 1
    var useVirtualLens: Bool { !pipEnabled && !slowMotion }
    private var singleBackOnly: Bool { slowMotion || useVirtualLens }
    private var recordingSlowMotion = false
    private var configured = false
    private var finishingOutputs = 0
    private var backDeviceRef: AVCaptureDevice?
    private var finishedURLs: [Bool: URL] = [:]
    private var recordingMainIsBack = true
    private var recordingStart: Date?
    private var swapEvents: [(offset: TimeInterval, mainIsBack: Bool)] = []

    func noteSwap(mainIsBack: Bool) {
        let changed = self.mainIsBack != mainIsBack
        self.mainIsBack = mainIsBack
        if changed, !pipEnabled, !isRecording, configured {
            sessionQueue.async { [weak self] in
                guard let self, !self.isRecording else { return }
                if self.activeSession.isRunning { self.activeSession.stopRunning() }
                self.teardown()
                self.configured = self.configure()
                if self.configured { self.activeSession.startRunning() }
            }
        }
        guard isRecording, let recordingStart else { return }
        swapEvents.append((Date().timeIntervalSince(recordingStart), mainIsBack))
    }
    private var backConnections: [AVCaptureConnection] = []

    var isSupported: Bool { AVCaptureMultiCamSession.isMultiCamSupported }

    override init() {
        super.init()
        // Attach preview layers to the session on the main thread, before
        // they enter the view hierarchy; connections are added later on
        // the session queue.
        backPreviewLayer.setSessionWithNoConnection(session)
        frontPreviewLayer.setSessionWithNoConnection(session)
        backPreviewLayer.videoGravity = .resizeAspectFill
        frontPreviewLayer.videoGravity = .resizeAspectFill
    }

    private func onMain(_ work: @escaping () -> Void) {
        if Thread.isMainThread { work() } else { DispatchQueue.main.async(execute: work) }
    }

    func start() {
        guard isSupported else {
            errorMessage = L("This device does not support simultaneous front and rear capture.")
            return
        }
        Task { @MainActor in
            let cameraOK = await AVCaptureDevice.requestAccess(for: .video)
            let micOK = await AVCaptureDevice.requestAccess(for: .audio)
            guard cameraOK else {
                errorMessage = L("Camera access was denied. Allow it in Settings > Privacy & Security > Camera.")
                return
            }
            if !micOK {
                errorMessage = L("Microphone access was denied; video will be recorded without audio.")
            }
            sessionQueue.async { [weak self] in
                guard let self else { return }
                if !self.configured {
                    self.configured = self.configure()
                }
                if self.configured && !self.activeSession.isRunning {
                    self.activeSession.startRunning()
                }
                let ready = self.configured
                self.onMain { self.isReady = ready }
            }
        }
    }

    /// Movie outputs can leave the session stopped after a take on some
    /// devices, freezing the preview on the last frame; restart it.
    func resumePreview() {
        sessionQueue.async { [weak self] in
            guard let self, self.configured, !self.activeSession.isRunning else { return }
            self.activeSession.startRunning()
        }
    }

    func stop() {
        if isRecording { toggleRecording() }
        sessionQueue.async { [weak self] in
            guard let self, self.activeSession.isRunning else { return }
            self.activeSession.stopRunning()
        }
    }

    func toggleRecording() {
        if isRecording {
            if backOutput.isRecording { backOutput.stopRecording() }
            if frontOutput.isRecording { frontOutput.stopRecording() }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                if UserDefaults.standard.object(forKey: "dualcam.soundRecord") as? Bool ?? true {
                    AudioServicesPlaySystemSound(1118)
                }
            }
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
            return
        }
        savedMessage = false
        errorMessage = nil
        let stamp = UUID().uuidString
        let backURL = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("DualCam-rear-\(stamp).mov")
        let frontURL = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("DualCam-front-\(stamp).mov")
        finishingOutputs = pipEnabled ? 2 : 1
        finishedURLs = [:]
        recordingMainIsBack = mainIsBack
        recordingSlowMotion = slowMotion
        recordingStart = Date()
        if UserDefaults.standard.object(forKey: "dualcam.soundRecord") as? Bool ?? true {
            AudioServicesPlaySystemSound(1117)
        }
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        swapEvents = []
        isRecording = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { [weak self] in
            guard let self, self.isRecording else { return }
            if self.pipEnabled {
                self.backOutput.startRecording(to: backURL, recordingDelegate: self)
                self.frontOutput.startRecording(to: frontURL, recordingDelegate: self)
            } else {
                // Single mode wires only backOutput, to the front device
                // too when the front camera is main.
                self.backOutput.startRecording(to: backURL, recordingDelegate: self)
            }
        }
    }

    func applyQuality(maxDimension: Int32, fps: Double) {
        targetMaxDimension = maxDimension
        targetFPS = fps
        sessionQueue.async { [weak self] in
            guard let self, !self.isRecording else { return }
            if self.activeSession.isRunning { self.activeSession.stopRunning() }
            self.teardown()
            self.configured = self.configure()
            if self.configured { self.activeSession.startRunning() }
            let ready = self.configured
            self.onMain { self.isReady = ready }
        }
    }

    func setPipEnabled(_ enabled: Bool) {
        guard pipEnabled != enabled else { return }
        pipEnabled = enabled
        sessionQueue.async { [weak self] in
            guard let self, !self.isRecording, self.configured else { return }
            if self.activeSession.isRunning { self.activeSession.stopRunning() }
            self.teardown()
            self.configured = self.configure()
            if self.configured { self.activeSession.startRunning() }
            let ready = self.configured
            self.onMain { self.isReady = ready }
        }
    }

    func setBackLens(_ type: AVCaptureDevice.DeviceType) {
        guard backLensType != type else { return }
        backLensType = type
        sessionQueue.async { [weak self] in
            guard let self, !self.isRecording else { return }
            if self.activeSession.isRunning { self.activeSession.stopRunning() }
            self.teardown()
            self.configured = self.configure()
            if self.configured { self.activeSession.startRunning() }
            let ready = self.configured
            self.onMain { self.isReady = ready }
        }
    }

    func setTorch(on: Bool) {
        guard let device = backDeviceRef, device.hasTorch else { return }
        sessionQueue.async {
            do {
                try device.lockForConfiguration()
                device.torchMode = on ? .on : .off
                device.unlockForConfiguration()
            } catch {}
        }
    }

    func capturePhoto(mainIsBack: Bool) {
        photoImages = [:]
        photoMainIsBack = mainIsBack
        if UserDefaults.standard.object(forKey: "dualcam.soundPhoto") as? Bool ?? true {
            AudioServicesPlaySystemSound(1108)
        }
        // Single mode wires only backPhotoOutput/backOutput, to the front
        // device too when the front camera is main; frontPhotoOutput and
        // frontOutput are not in the session then.
        let outputs: [(AVCapturePhotoOutput, Bool)] = pipEnabled
            ? [(backPhotoOutput, true), (frontPhotoOutput, false)]
            : [(backPhotoOutput, mainIsBack)]
        let mainOutput = backPhotoOutput
        if !pipEnabled, !mainOutput.isLivePhotoCaptureSupported, !isRecording {
            let movieOutput = backOutput
            if !movieOutput.isRecording {
                let url = FileManager.default.temporaryDirectory
                    .appendingPathComponent("fakelive-\(UUID().uuidString).mov")
                fakeLiveMovieURL = url
                fakeLiveDone = false
                let delegate = FakeLiveDelegate { [weak self] in
                    DispatchQueue.main.async {
                        guard let self else { return }
                        self.fakeLiveDone = true
                        self.fakeLiveDelegate = nil
                        if !self.photoImages.isEmpty {
                            self.saveCompositePhoto()
                        }
                    }
                }
                fakeLiveDelegate = delegate
                movieOutput.startRecording(to: url, recordingDelegate: delegate)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
                    self?.performPhotoCapture(outputs: outputs)
                }
                return
            }
        }
        if pipEnabled, !isRecording, !backOutput.isRecording, !frontOutput.isRecording {
            dualFakeURLs = [:]
            dualFakeDone = 0
            dualFakeDelegates = []
            for (output, isBack) in [(backOutput, true), (frontOutput, false)] {
                let url = FileManager.default.temporaryDirectory
                    .appendingPathComponent("duallive-\(UUID().uuidString).mov")
                dualFakeURLs[isBack] = url
                let delegate = FakeLiveDelegate { [weak self] in
                    DispatchQueue.main.async {
                        guard let self else { return }
                        self.dualFakeDone += 1
                        if self.dualFakeDone >= 2, !self.photoImages.isEmpty {
                            self.saveCompositePhoto()
                        }
                    }
                }
                dualFakeDelegates.append(delegate)
                output.startRecording(to: url, recordingDelegate: delegate)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
                self?.performPhotoCapture(outputs: outputs)
            }
            return
        }
        performPhotoCapture(outputs: outputs)
    }

    private func performPhotoCapture(outputs: [(AVCapturePhotoOutput, Bool)]) {
        for (output, isBack) in outputs {
            let settings = AVCapturePhotoSettings()
            if isBack && flashOn && output.supportedFlashModes.contains(.on) {
                settings.flashMode = .on
            }
            var liveURL: URL?
            if !pipEnabled, output.isLivePhotoCaptureSupported {
                output.isLivePhotoCaptureEnabled = true
                let url = FileManager.default.temporaryDirectory
                    .appendingPathComponent("live-\(UUID().uuidString).mov")
                settings.livePhotoMovieFileURL = url
                liveURL = url
            }
            output.capturePhoto(with: settings, delegate: PhotoCaptureDelegate(liveURL: liveURL) { [weak self] image, live in
                DispatchQueue.main.async {
                    guard let self else { return }
                    if let image { self.photoImages[isBack] = image }
                    if let live { self.pendingLiveURL = live }
                    if self.photoImages.count == (self.pipEnabled ? 2 : 1) {
                        if self.pipEnabled, !self.dualFakeURLs.isEmpty, self.dualFakeDone < 2 {
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) {
                                if self.backOutput.isRecording { self.backOutput.stopRecording() }
                                if self.frontOutput.isRecording { self.frontOutput.stopRecording() }
                            }
                        } else if let movieURL = self.fakeLiveMovieURL, !self.fakeLiveDone {
                            let movieOutput = self.backOutput
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) {
                                if movieOutput.isRecording { movieOutput.stopRecording() }
                            }
                            _ = movieURL
                        } else {
                            self.saveCompositePhoto()
                        }
                    }
                }
            })
        }
    }

    private func saveSinglePhoto(data: Data, live: URL?) {
        PHPhotoLibrary.requestAuthorization(for: .addOnly) { [weak self] status in
            guard status == .authorized || status == .limited else { return }
            PHPhotoLibrary.shared().performChanges {
                let request = PHAssetCreationRequest.forAsset()
                request.addResource(with: .photo, data: data, options: nil)
                if let live {
                    request.addResource(with: .pairedVideo, fileURL: live, options: nil)
                }
            } completionHandler: { success, _ in
                if let live { try? FileManager.default.removeItem(at: live) }
                if success { DispatchQueue.main.async { self?.fetchLatestThumbnail() } }
            }
        }
    }

    private static func photoDataWithContentID(_ data: Data, uuid: String) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let type = CGImageSourceGetType(source) else { return nil }
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, type, 1, nil) else { return nil }
        var props = (CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any]) ?? [:]
        var maker = (props[kCGImagePropertyMakerAppleDictionary as String] as? [String: Any]) ?? [:]
        maker["17"] = uuid
        props[kCGImagePropertyMakerAppleDictionary as String] = maker
        CGImageDestinationAddImageFromSource(dest, source, 0, props as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return out as Data
    }

    private static func exportMovieWithContentID(_ url: URL, to out: URL,
                                                 uuid: String,
                                                 completion: @escaping (Bool) -> Void) {
        let asset = AVURLAsset(url: url)
        guard let export = AVAssetExportSession(asset: asset,
                                                presetName: AVAssetExportPresetPassthrough) else {
            completion(false)
            return
        }
        func item(_ key: String, _ value: Any) -> AVMetadataItem {
            let meta = AVMutableMetadataItem()
            meta.identifier = AVMetadataIdentifier(rawValue: "mdta/\(key)")
            meta.keySpace = .quickTimeMetadata
            meta.key = key as NSString
            meta.value = value as? NSCopying & NSObjectProtocol
            return meta
        }
        export.metadata = [
            item("com.apple.quicktime.content.identifier", uuid),
            item("com.apple.quicktime.still-image-time", 0),
        ]
        export.outputURL = out
        export.outputFileType = .mov
        export.exportAsynchronously {
            DispatchQueue.main.async {
                completion(export.status == .completed)
            }
        }
    }

    private func saveCompositePhoto() {
        if !pipEnabled, let single = photoImages.values.first {
            photoImages = [:]
            if let rawData = single.jpegData(compressionQuality: 0.92) {
                var data = rawData
                var live = pendingLiveURL
                pendingLiveURL = nil
                if live == nil, let fake = fakeLiveMovieURL {
                    let uuid = UUID().uuidString
                    data = Self.photoDataWithContentID(rawData, uuid: uuid) ?? rawData
                    let exported = FileManager.default.temporaryDirectory
                        .appendingPathComponent("livepair-\(UUID().uuidString).mov")
                    fakeLiveMovieURL = nil
                    fakeLiveDone = false
                    Self.exportMovieWithContentID(fake, to: exported, uuid: uuid) { [weak self] ok in
                        try? FileManager.default.removeItem(at: fake)
                        self?.saveSinglePhoto(data: data, live: ok ? exported : nil)
                    }
                    return
                }
                saveSinglePhoto(data: data, live: live)
                return
            }
            return
        }
        guard let back = photoImages[true], let front = photoImages[false] else { return }
        photoImages = [:]
        let main = photoMainIsBack ? back : front
        let pip = photoMainIsBack ? front : back
        let size = CGSize(width: 1080, height: 1920)
        let renderer = UIGraphicsImageRenderer(size: size)
        let composite = renderer.image { _ in
            Self.drawAspectFill(main, in: CGRect(origin: .zero, size: size))
            let pipWidth: CGFloat = 300
            let pipRect = CGRect(x: size.width - pipWidth - 36, y: 36,
                                 width: pipWidth, height: pipWidth * 16 / 9)
            let path = UIBezierPath(roundedRect: pipRect, cornerRadius: 36)
            path.addClip()
            Self.drawAspectFill(pip, in: pipRect)
        }
        guard let rawData = composite.jpegData(compressionQuality: 0.92) else { return }
        if let backURL = dualFakeURLs[true], let frontURL = dualFakeURLs[false] {
            dualFakeURLs = [:]
            dualFakeDone = 0
            dualFakeDelegates = []
            let mainIsBack = photoMainIsBack
            Task {
                let movie = await Self.composePictureInPicture(
                    backURL: backURL, frontURL: frontURL,
                    mainIsBack: mainIsBack, swapEvents: [])
                await MainActor.run {
                    try? FileManager.default.removeItem(at: backURL)
                    try? FileManager.default.removeItem(at: frontURL)
                    guard let movie else {
                        self.saveSinglePhoto(data: rawData, live: nil)
                        return
                    }
                    let uuid = UUID().uuidString
                    let data = Self.photoDataWithContentID(rawData, uuid: uuid) ?? rawData
                    let exported = FileManager.default.temporaryDirectory
                        .appendingPathComponent("duallivepair-\(UUID().uuidString).mov")
                    Self.exportMovieWithContentID(movie, to: exported, uuid: uuid) { ok in
                        try? FileManager.default.removeItem(at: movie)
                        self.saveSinglePhoto(data: data, live: ok ? exported : nil)
                        self.savedMessage = true
                    }
                }
            }
            return
        }
        let data = rawData
        PHPhotoLibrary.requestAuthorization(for: .addOnly) { [weak self] status in
            guard status == .authorized || status == .limited else { return }
            PHPhotoLibrary.shared().performChanges {
                PHAssetCreationRequest.forAsset().addResource(with: .photo, data: data, options: nil)
            } completionHandler: { success, _ in
                if success {
                    DispatchQueue.main.async {
                        self?.savedMessage = true
                        self?.fetchLatestThumbnail()
                    }
                }
            }
        }
    }

    private static func drawAspectFill(_ image: UIImage, in rect: CGRect) {
        let scale = max(rect.width / image.size.width, rect.height / image.size.height)
        let w = image.size.width * scale
        let h = image.size.height * scale
        image.draw(in: CGRect(x: rect.midX - w / 2, y: rect.midY - h / 2, width: w, height: h))
    }

    func focus(at point: CGPoint) {
        guard let device = backDeviceRef else { return }
        sessionQueue.async {
            do {
                try device.lockForConfiguration()
                if device.isFocusPointOfInterestSupported {
                    device.focusPointOfInterest = point
                    device.focusMode = .autoFocus
                }
                if device.isExposurePointOfInterestSupported {
                    device.exposurePointOfInterest = point
                    device.exposureMode = .autoExpose
                }
                device.unlockForConfiguration()
            } catch {}
        }
    }

    func setZoom(_ factor: CGFloat, animated: Bool = false) {
        currentZoom = factor
        sessionQueue.async { [weak self] in
            guard let self else { return }
            if let device = self.backDeviceRef {
                do {
                    try device.lockForConfiguration()
                    // The x2 mapping is the rear triple camera's device
                    // scale (1=.5x, 2=1x, 10=5x); the front camera and
                    // physical lenses take the display factor as-is.
                    let deviceFactor = (self.useVirtualLens && self.mainIsBack)
                        ? factor * 2 : factor
                    let clamped = min(max(deviceFactor, device.minAvailableVideoZoomFactor),
                                      device.maxAvailableVideoZoomFactor)
                    if animated {
                        device.ramp(toVideoZoomFactor: clamped, withRate: 3.0)
                    } else {
                        device.videoZoomFactor = clamped
                    }
                    device.unlockForConfiguration()
                } catch {}
            }
        }
    }

    func fetchLatestThumbnail() {
        GalleryCache.shared.refresh()
        let options = PHFetchOptions()
        options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        options.fetchLimit = 1
        guard let asset = PHAsset.fetchAssets(with: options).firstObject else {
            DispatchQueue.main.async { self.thumbnail = nil }
            return
        }
        PHImageManager.default().requestImage(for: asset,
                                              targetSize: CGSize(width: 120, height: 120),
                                              contentMode: .aspectFill,
                                              options: nil) { [weak self] image, _ in
            DispatchQueue.main.async { self?.thumbnail = image }
        }
    }

    // MARK: - Session setup (session queue)

    private func configure() -> Bool {
        // Only bind layers that will receive a connection this configure;
        // binding the idle layer to the same session makes the preview
        // connection fail to add.
        if singleBackOnly && !mainIsBack {
            frontPreviewLayer.setSessionWithNoConnection(activeSession)
        } else {
            backPreviewLayer.setSessionWithNoConnection(activeSession)
            if !singleBackOnly {
                frontPreviewLayer.setSessionWithNoConnection(session)
            }
        }
        guard let backDevice = (singleBackOnly && !mainIsBack
                ? AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .front)
                : useVirtualLens
                ? AVCaptureDevice.default(.builtInTripleCamera, for: .video, position: .back)
                : AVCaptureDevice.default(backLensType, for: .video, position: .back))
                ?? AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back),
              let frontDevice = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .front)
        else {
            reportError(L("Could not find both front and rear cameras."))
            return false
        }
        backDeviceRef = backDevice
        let dbg = "\(backDevice.deviceType.rawValue) zoom \(backDevice.minAvailableVideoZoomFactor)-\(backDevice.maxAvailableVideoZoomFactor) switch \(backDevice.virtualDeviceSwitchOverVideoZoomFactors)"
        onMain { self.debugInfo = dbg }
        // Try 1080p-class formats first, then step down until the pair fits
        // the multi-cam hardware budget. On a 16 Pro Max the largest
        // multi-cam formats for both cameras together exceed it, which
        // leaves a black preview and unusable outputs.
        var lastCost: Float = 0
        for maxDimension: Int32 in [targetMaxDimension, 2560, 1920, 1280, 960, 640] where maxDimension <= targetMaxDimension {
            pickFormat(for: backDevice, maxDimension: maxDimension)
            pickFormat(for: frontDevice, maxDimension: maxDimension)
            if attemptConfigure(backDevice: backDevice, frontDevice: frontDevice) {
                if (try? backDevice.lockForConfiguration()) != nil {
                    let deviceFactor = (useVirtualLens && mainIsBack)
                        ? currentZoom * 2 : currentZoom
                    backDevice.videoZoomFactor = min(
                        max(deviceFactor, backDevice.minAvailableVideoZoomFactor),
                        backDevice.maxAvailableVideoZoomFactor)
                    backDevice.unlockForConfiguration()
                }
                return true
            }
            lastCost = session.hardwareCost
            teardown()
        }
        reportError(L("Could not configure the dual camera session.") + " (hardwareCost \(String(format: "%.2f", lastCost)))")
        return false
    }

    private func teardown() {
        for sess in [session as AVCaptureSession, singleSession] {
            sess.beginConfiguration()
            for input in sess.inputs { sess.removeInput(input) }
            for output in sess.outputs { sess.removeOutput(output) }
            sess.commitConfiguration()
        }
    }

    private func attemptConfigure(backDevice: AVCaptureDevice, frontDevice: AVCaptureDevice) -> Bool {
        activeSession.beginConfiguration()
        activeSession.sessionPreset = .inputPriority

        guard let backInput = try? AVCaptureDeviceInput(device: backDevice),
              let frontInput = try? AVCaptureDeviceInput(device: frontDevice),
              activeSession.canAddInput(backInput),
              singleBackOnly || activeSession.canAddInput(frontInput),
              activeSession.canAddOutput(backOutput),
              singleBackOnly || activeSession.canAddOutput(frontOutput),
              slowMotion || activeSession.canAddOutput(backPhotoOutput),
              singleBackOnly || activeSession.canAddOutput(frontPhotoOutput)
        else {
            activeSession.commitConfiguration()
            return false
        }
        activeSession.addInputWithNoConnections(backInput)
        if !singleBackOnly { activeSession.addInputWithNoConnections(frontInput) }
        activeSession.addOutputWithNoConnections(backOutput)
        if !singleBackOnly { activeSession.addOutputWithNoConnections(frontOutput) }
        if !slowMotion { activeSession.addOutputWithNoConnections(backPhotoOutput) }
        if !singleBackOnly { activeSession.addOutputWithNoConnections(frontPhotoOutput) }
        if !slowMotion, backPhotoOutput.isLivePhotoCaptureSupported {
            backPhotoOutput.isLivePhotoCaptureEnabled = true
        }
        if !singleBackOnly, frontPhotoOutput.isLivePhotoCaptureSupported {
            frontPhotoOutput.isLivePhotoCaptureEnabled = true
        }

        guard let backPort = backInput.ports(for: .video,
                                             sourceDeviceType: backDevice.deviceType,
                                             sourceDevicePosition: backDevice.position).first,
              let frontPort = singleBackOnly ? backPort : frontInput.ports(
                                               for: .video,
                                               sourceDeviceType: frontDevice.deviceType,
                                               sourceDevicePosition: frontDevice.position).first
        else {
            activeSession.commitConfiguration()
            return false
        }
        var wired = true
        backConnections = []
        if let c = addConnection(port: backPort, to: backOutput, mirrored: backDevice.position == .front) {
            backConnections.append(c)
        } else { wired = false }
        if !singleBackOnly {
            wired = addConnection(port: frontPort, to: frontOutput, mirrored: true) != nil && wired
        }
        if let c = addPreviewConnection(port: backPort, to: (singleBackOnly && !mainIsBack) ? frontPreviewLayer : backPreviewLayer, mirrored: backDevice.position == .front) {
            backConnections.append(c)
        } else { wired = false }
        if !singleBackOnly {
            wired = addPreviewConnection(port: frontPort, to: frontPreviewLayer, mirrored: true) != nil && wired
        }
        if !slowMotion {
            if let c = addConnection(port: backPort, to: backPhotoOutput, mirrored: backDevice.position == .front) {
                backConnections.append(c)
            } else { wired = false }
        }
        if !singleBackOnly {
            wired = addConnection(port: frontPort, to: frontPhotoOutput, mirrored: true) != nil && wired
        }

        // Audio goes on the rear video only; one microphone input cannot be
        // fanned out to both movie outputs reliably across devices.
        if let mic = AVCaptureDevice.default(for: .audio),
           let micInput = try? AVCaptureDeviceInput(device: mic),
           activeSession.canAddInput(micInput) {
            activeSession.addInputWithNoConnections(micInput)
            if let micPort = micInput.ports.first(where: { $0.mediaType == .audio }) {
                let connection = AVCaptureConnection(inputPorts: [micPort], output: backOutput)
                if activeSession.canAddConnection(connection) {
                    activeSession.addConnection(connection)
                }
            }
        }
        activeSession.commitConfiguration()
        return wired && (singleBackOnly || session.hardwareCost <= 1.0)
    }

    @discardableResult
    private func addConnection(port: AVCaptureInput.Port, to output: AVCaptureOutput, mirrored: Bool) -> AVCaptureConnection? {
        let connection = AVCaptureConnection(inputPorts: [port], output: output)
        if connection.isVideoOrientationSupported {
            connection.videoOrientation = .portrait
        }
        if connection.isVideoMirroringSupported {
            // Setting isVideoMirrored throws while automatic adjustment is
            // on (the default for preview connections).
            connection.automaticallyAdjustsVideoMirroring = false
            connection.isVideoMirrored = mirrored
        }
        guard activeSession.canAddConnection(connection) else { return nil }
        activeSession.addConnection(connection)
        return connection
    }

    @discardableResult
    private func addPreviewConnection(port: AVCaptureInput.Port,
                                      to layer: AVCaptureVideoPreviewLayer, mirrored: Bool) -> AVCaptureConnection? {
        let connection = AVCaptureConnection(inputPort: port, videoPreviewLayer: layer)
        if connection.isVideoOrientationSupported {
            connection.videoOrientation = .portrait
        }
        if connection.isVideoMirroringSupported {
            connection.automaticallyAdjustsVideoMirroring = false
            connection.isVideoMirrored = mirrored
        }
        guard activeSession.canAddConnection(connection) else { return nil }
        activeSession.addConnection(connection)
        return connection
    }

    /// Largest multi-cam format at or below `maxDimension` that runs at
    /// 30 fps. Must be set before the device input joins the activeSession.
    private func pickFormat(for device: AVCaptureDevice, maxDimension: Int32) {
        let candidates = device.formats.filter { format in
            guard singleBackOnly || format.isMultiCamSupported else { return false }
            let dims = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
            guard dims.width <= maxDimension, dims.height <= maxDimension else { return false }
            return format.videoSupportedFrameRateRanges.contains {
                $0.minFrameRate <= targetFPS && $0.maxFrameRate >= targetFPS
            }
        }
        let best = candidates.max { a, b in
            let da = CMVideoFormatDescriptionGetDimensions(a.formatDescription)
            let db = CMVideoFormatDescriptionGetDimensions(b.formatDescription)
            return Int(da.width) * Int(da.height) < Int(db.width) * Int(db.height)
        }
        guard let best else { return }
        do {
            try device.lockForConfiguration()
            device.activeFormat = best
            if !slowMotion {
                device.activeVideoMinFrameDuration = CMTime(value: 1, timescale: CMTimeScale(targetFPS))
                device.activeVideoMaxFrameDuration = CMTime(value: 1, timescale: CMTimeScale(targetFPS))
            }
            device.unlockForConfiguration()
        } catch {
            // Keep the device default format; the session may still work.
        }
    }

    private func reportError(_ message: String) {
        onMain { self.errorMessage = message }
    }
}

extension DualCameraModel: AVCaptureFileOutputRecordingDelegate {
    nonisolated func fileOutput(_ output: AVCaptureFileOutput,
                                didFinishRecordingTo outputFileURL: URL,
                                from connections: [AVCaptureConnection],
                                error: Error?) {
        DispatchQueue.main.async {
            if let error {
                self.errorMessage = error.localizedDescription
                try? FileManager.default.removeItem(at: outputFileURL)
            } else {
                self.finishedURLs[output === self.backOutput] = outputFileURL
            }
            self.finishingOutputs -= 1
            if self.finishingOutputs <= 0 {
                self.isRecording = false
                self.finishRecording()
                self.resumePreview()
            }
        }
    }

    /// Compose a stock-style picture-in-picture file from the two takes,
    /// then save it plus both originals to Photos.
    private func finishRecording() {
        guard let backURL = finishedURLs[true], let frontURL = finishedURLs[false] else {
            let urls = Array(finishedURLs.values)
            finishedURLs = [:]
            if recordingSlowMotion, let url = urls.first {
                isComposing = true
                Task {
                    let slowed = await Self.exportSlowed(url)
                    await MainActor.run {
                        self.isComposing = false
                        self.resumePreview()
                        self.saveToPhotos(slowed ?? url)
                        if slowed != nil {
                            try? FileManager.default.removeItem(at: url)
                        }
                    }
                }
            } else {
                for url in urls { saveToPhotos(url) }
            }
            return
        }
        finishedURLs = [:]
        isComposing = true
        let mainIsBack = recordingMainIsBack
        let events = swapEvents
        Task {
            let composite = await Self.composePictureInPicture(backURL: backURL,
                                                               frontURL: frontURL,
                                                               mainIsBack: mainIsBack, swapEvents: events)
            await MainActor.run {
                self.isComposing = false
                self.resumePreview()
                if let composite {
                    self.saveToPhotos(composite)
                    try? FileManager.default.removeItem(at: backURL)
                    try? FileManager.default.removeItem(at: frontURL)
                } else {
                    self.saveToPhotos(backURL)
                    self.saveToPhotos(frontURL)
                }
            }
        }
    }

    /// High-fps capture stretched to play as 30 fps. The factor follows
    /// the recorded track's actual frame rate (240 -> 8x, 120 -> 4x),
    /// since the capture frame duration is not locked.
    private static func exportSlowed(_ url: URL) async -> URL? {
        let asset = AVURLAsset(url: url)
        guard let track = try? await asset.loadTracks(withMediaType: .video).first,
              let duration = try? await asset.load(.duration)
        else { return nil }
        let recordedFPS = Double((try? await track.load(.nominalFrameRate)) ?? 240)
        let stretch = max(1.0, recordedFPS / 30.0)
        let composition = AVMutableComposition()
        guard let compTrack = composition.addMutableTrack(
            withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid)
        else { return nil }
        compTrack.preferredTransform =
            (try? await track.load(.preferredTransform)) ?? .identity
        do {
            try compTrack.insertTimeRange(
                CMTimeRange(start: .zero, duration: duration), of: track, at: .zero)
            compTrack.scaleTimeRange(
                CMTimeRange(start: .zero, duration: duration),
                toDuration: CMTimeMultiplyByFloat64(duration, multiplier: stretch))
            if let audio = try? await asset.loadTracks(withMediaType: .audio).first,
               let audioTrack = composition.addMutableTrack(
                   withMediaType: .audio,
                   preferredTrackID: kCMPersistentTrackID_Invalid) {
                try audioTrack.insertTimeRange(
                    CMTimeRange(start: .zero, duration: duration),
                    of: audio, at: .zero)
                audioTrack.scaleTimeRange(
                    CMTimeRange(start: .zero, duration: duration),
                    toDuration: CMTimeMultiplyByFloat64(duration, multiplier: stretch))
            }
        } catch { return nil }
        let out = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("DualCam-slow-\(UUID().uuidString).mov")
        guard let export = AVAssetExportSession(
            asset: composition, presetName: AVAssetExportPresetHighestQuality)
        else { return nil }
        export.outputURL = out
        export.outputFileType = .mov
        export.shouldOptimizeForNetworkUse = true
        await export.export()
        return export.status == .completed ? out : nil
    }

    private static func composePictureInPicture(backURL: URL, frontURL: URL,
                                                mainIsBack: Bool,
                                                swapEvents: [(offset: TimeInterval, mainIsBack: Bool)]) async -> URL? {
        let backAsset = AVURLAsset(url: backURL)
        let frontAsset = AVURLAsset(url: frontURL)
        guard let backTrack = try? await backAsset.loadTracks(withMediaType: .video).first,
              let frontTrack = try? await frontAsset.loadTracks(withMediaType: .video).first,
              let backDuration = try? await backAsset.load(.duration),
              let frontDuration = try? await frontAsset.load(.duration)
        else { return nil }
        let duration = min(backDuration, frontDuration)
        let range = CMTimeRange(start: .zero, duration: duration)

        let composition = AVMutableComposition()
        guard let mainCompTrack = composition.addMutableTrack(withMediaType: .video,
                                                              preferredTrackID: kCMPersistentTrackID_Invalid),
              let pipCompTrack = composition.addMutableTrack(withMediaType: .video,
                                                             preferredTrackID: kCMPersistentTrackID_Invalid)
        else { return nil }
        do {
            try mainCompTrack.insertTimeRange(range, of: backTrack, at: .zero)
            try pipCompTrack.insertTimeRange(range, of: frontTrack, at: .zero)
            if let audioTrack = try? await backAsset.loadTracks(withMediaType: .audio).first,
               let audioCompTrack = composition.addMutableTrack(withMediaType: .audio,
                                                                preferredTrackID: kCMPersistentTrackID_Invalid) {
                try audioCompTrack.insertTimeRange(range, of: audioTrack, at: .zero)
            }
        } catch { return nil }

        let renderSize = CGSize(width: 1080, height: 1920)
        func transform(for track: AVAssetTrack, target: CGRect, fill: Bool) async -> CGAffineTransform {
            let natural = (try? await track.load(.naturalSize)) ?? renderSize
            let preferred = (try? await track.load(.preferredTransform)) ?? .identity
            let oriented = CGRect(origin: .zero, size: natural).applying(preferred)
            let scale = fill
                ? max(target.width / oriented.width, target.height / oriented.height)
                : min(target.width / oriented.width, target.height / oriented.height)
            let scaledWidth = oriented.width * scale
            let scaledHeight = oriented.height * scale
            let tx = target.minX + (target.width - scaledWidth) / 2 - oriented.minX * scale
            let ty = target.minY + (target.height - scaledHeight) / 2 - oriented.minY * scale
            return preferred
                .concatenating(CGAffineTransform(scaleX: scale, y: scale))
                .concatenating(CGAffineTransform(translationX: tx, y: ty))
        }
        let pipWidth: CGFloat = 300
        let pipRect = CGRect(x: renderSize.width - pipWidth - 36, y: 36,
                             width: pipWidth, height: pipWidth * 16 / 9)
        let fullRect = CGRect(origin: .zero, size: renderSize)
        let backFull = await transform(for: backTrack, target: fullRect, fill: true)
        let frontFull = await transform(for: frontTrack, target: fullRect, fill: true)
        let backPip = await transform(for: backTrack, target: pipRect, fill: true)
        let frontPip = await transform(for: frontTrack, target: pipRect, fill: true)
        let backHeight = (try? await backTrack.load(.naturalSize).height) ?? renderSize.height
        let frontHeight = (try? await frontTrack.load(.naturalSize).height) ?? renderSize.height
        // Segment the composition at every main-camera swap so the
        // recorded picture follows the preview swaps.
        var points: [(TimeInterval, Bool)] = [(0, mainIsBack)]
        for event in swapEvents where event.offset > 0.05 && event.offset < duration.seconds - 0.05 {
            points.append((event.offset, event.mainIsBack))
        }
        var instructions: [PipInstruction] = []
        for (index, point) in points.enumerated() {
            let start = CMTime(seconds: point.0, preferredTimescale: 600)
            let end = index + 1 < points.count
                ? CMTime(seconds: points[index + 1].0, preferredTimescale: 600)
                : duration
            let segmentRange = CMTimeRange(start: start, end: end)
            let backIsMain = point.1
            instructions.append(PipInstruction(
                timeRange: segmentRange,
                mainTrackID: backIsMain ? mainCompTrack.trackID : pipCompTrack.trackID,
                pipTrackID: backIsMain ? pipCompTrack.trackID : mainCompTrack.trackID,
                mainTransform: backIsMain ? backFull : frontFull,
                pipTransform: backIsMain ? frontPip : backPip,
                mainNaturalHeight: backIsMain ? backHeight : frontHeight,
                pipNaturalHeight: backIsMain ? frontHeight : backHeight,
                pipRect: pipRect,
                renderSize: renderSize))
        }
        let videoComposition = AVMutableVideoComposition()
        videoComposition.renderSize = renderSize
        videoComposition.frameDuration = CMTime(value: 1, timescale: 30)
        videoComposition.customVideoCompositorClass = PipCompositor.self
        videoComposition.instructions = instructions

        let outputURL = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("DualCam-pip-\(UUID().uuidString).mp4")
        guard let export = AVAssetExportSession(asset: composition,
                                                presetName: AVAssetExportPresetHighestQuality)
        else { return nil }
        export.outputURL = outputURL
        export.outputFileType = .mp4
        export.videoComposition = videoComposition
        export.shouldOptimizeForNetworkUse = true
        await export.export()
        return export.status == .completed ? outputURL : nil
    }

    private func saveToPhotos(_ url: URL) {
        PHPhotoLibrary.requestAuthorization(for: .addOnly) { [weak self] status in
            guard status == .authorized || status == .limited else {
                DispatchQueue.main.async {
                    self?.errorMessage = L("Photo library access was denied; the recording was not saved.")
                }
                try? FileManager.default.removeItem(at: url)
                return
            }
            PHPhotoLibrary.shared().performChanges {
                PHAssetCreationRequest.creationRequestForAssetFromVideo(atFileURL: url)
            } completionHandler: { success, error in
                try? FileManager.default.removeItem(at: url)
                DispatchQueue.main.async {
                    if success {
                        self?.savedMessage = true
                        self?.fetchLatestThumbnail()
                    } else if let error {
                        self?.errorMessage = error.localizedDescription
                    }
                }
            }
        }
    }
}

// MARK: - Stock-style camera interface

private enum PipCorner { case topLeading, topTrailing, bottomLeading, bottomTrailing }

private final class DualPreviewView: UIView {
    var mainLayer: AVCaptureVideoPreviewLayer?
    var pipLayer: AVCaptureVideoPreviewLayer?
    var pipFrame: CGRect = .zero {
        didSet { setNeedsLayout() }
    }
    private var animatingSwap = false

    override func layoutSubviews() {
        super.layoutSubviews()
        guard !animatingSwap else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        mainLayer?.frame = bounds
        mainLayer?.cornerRadius = 0
        mainLayer?.borderWidth = 0
        pipLayer?.frame = pipFrame
        pipLayer?.cornerRadius = 18
        pipLayer?.masksToBounds = true
        pipLayer?.borderWidth = 1
        pipLayer?.borderColor = UIColor.white.withAlphaComponent(0.7).cgColor
        CATransaction.commit()
    }

    /// The main picture stays put; the PiP window grows to fill the
    /// screen while the old main shrinks into the PiP frame.
    func animateSwap(expanding: AVCaptureVideoPreviewLayer,
                     shrinking: AVCaptureVideoPreviewLayer) {
        animatingSwap = true
        layer.addSublayer(expanding)
        CATransaction.begin()
        CATransaction.setAnimationDuration(0.38)
        CATransaction.setAnimationTimingFunction(
            CAMediaTimingFunction(name: .easeInEaseOut))
        CATransaction.setCompletionBlock { [weak self] in
            guard let self else { return }
            self.animatingSwap = false
            // The expanded layer is on top full-screen; bring the PiP
            // layer back above it or the small window stays hidden.
            if let pipLayer = self.pipLayer {
                self.layer.addSublayer(pipLayer)
            }
            self.setNeedsLayout()
            self.layoutIfNeeded()
        }
        expanding.frame = bounds
        expanding.cornerRadius = 0
        expanding.borderWidth = 0
        shrinking.frame = pipFrame
        shrinking.cornerRadius = 18
        shrinking.masksToBounds = true
        shrinking.borderWidth = 1
        shrinking.borderColor = UIColor.white.withAlphaComponent(0.7).cgColor
        CATransaction.commit()
    }
}

private struct DualPreview: UIViewRepresentable {
    let model: DualCameraModel
    let pipFrame: CGRect
    let mainIsBack: Bool
    var pipVisible: Bool = true

    func makeUIView(context: Context) -> DualPreviewView {
        let view = DualPreviewView()
        view.backgroundColor = .black
        view.layer.addSublayer(model.backPreviewLayer)
        view.layer.addSublayer(model.frontPreviewLayer)
        return view
    }

    func updateUIView(_ uiView: DualPreviewView, context: Context) {
        let newMain = mainIsBack ? model.backPreviewLayer : model.frontPreviewLayer
        let newPip = mainIsBack ? model.frontPreviewLayer : model.backPreviewLayer
        let swapped = uiView.mainLayer != nil && uiView.mainLayer !== newMain
        uiView.mainLayer = newMain
        uiView.pipLayer = newPip
        uiView.pipFrame = pipFrame
        newPip.isHidden = !pipVisible
        newMain.isHidden = false
        if swapped && pipVisible {
            uiView.animateSwap(expanding: newMain, shrinking: newPip)
        } else {
            if uiView.layer.sublayers?.last !== newPip {
                uiView.layer.addSublayer(newPip)
            }
            uiView.setNeedsLayout()
        }
    }
}

/// Full-screen interface modelled on the stock Camera app's Dual Capture:
/// rear camera full frame, front camera in a draggable picture-in-picture
/// window, mode strip, zoom pills and the familiar record button. It is
/// still an in-app tool — iOS does not let third-party apps add modes to
/// the stock Camera app — but the shooting experience matches.
struct CameraView: View {
    @StateObject private var model = DualCameraModel()
    @State private var pipCenter: CGPoint?
    @State private var zoom: CGFloat = 1
    @State private var zoomBase: CGFloat = 1
    @State private var recordStart: Date?
    @State private var focusPoint: CGPoint?
    @State private var showModeToast = false
    @State private var modeBlur = false
    @State private var mainIsBack = true
    @State private var showGallery = false
    @State private var torchOn = false
    @State private var isPhotoMode = true
    @State private var isSlowMotion = false
    @State private var pipEnabled = false
    @AppStorage("dualcam.is4K") private var is4K = false
    @AppStorage("dualcam.fps") private var fps = 30
    @State private var showFormat = false
    @Environment(\.scenePhase) private var scenePhase
    @State private var showGrid = false
    @State private var timerSeconds = 0
    @State private var countdown: Int?
    @State private var showControls = false
    @State private var showSettings = false

    var body: some View {
        GeometryReader { geo in
            let pipWidth = geo.size.width * 0.28
            let pipHeight = pipWidth * 16 / 9
            let pipFrame = pipFrame(in: geo.size, width: pipWidth, height: pipHeight)
            ZStack {
                DualPreview(model: model, pipFrame: pipFrame, mainIsBack: mainIsBack, pipVisible: pipEnabled)
                    .ignoresSafeArea()
                Color.clear
                    .contentShape(Rectangle())
                    .gesture(MagnificationGesture()
                        .onChanged { value in
                            // Front camera has no .5x; don't let the UI
                            // claim a zoom the device clamps away.
                            zoom = min(max(zoomBase * value,
                                           (mainIsBack || pipEnabled) ? 0.5 : 1), 5)
                            model.setZoom(zoom)
                        }
                        .onEnded { _ in
                            zoomBase = zoom
                        })
                    .onTapGesture { location in
                        focusPoint = location
                        model.focus(at: CGPoint(x: location.x / geo.size.width,
                                                y: location.y / geo.size.height))
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                            if focusPoint == location { focusPoint = nil }
                        }
                    }
                if let focusPoint {
                    RoundedRectangle(cornerRadius: 2)
                        .strokeBorder(.yellow, lineWidth: 1.5)
                        .frame(width: 72, height: 72)
                        .position(focusPoint)
                }
                if modeBlur {
                    Rectangle()
                        .fill(.ultraThinMaterial)
                        .ignoresSafeArea()
                        .allowsHitTesting(false)
                        .transition(.opacity)
                }
                if showGrid {
                    GridOverlay()
                        .ignoresSafeArea()
                        .allowsHitTesting(false)
                }
                if let countdown {
                    Text("\(countdown)")
                        .font(.system(size: 96, weight: .bold))
                        .foregroundStyle(.white)
                        .shadow(radius: 8)
                }
                // Draggable PiP window.
                if pipEnabled {
                Color.clear
                    .frame(width: pipFrame.width, height: pipFrame.height)
                    .contentShape(Rectangle())
                    .position(x: pipFrame.midX, y: pipFrame.midY)
                    .onTapGesture {
                        mainIsBack.toggle()
                        model.noteSwap(mainIsBack: mainIsBack)
                    }
                    .gesture(DragGesture(minimumDistance: 8)
                        .onChanged { value in
                            pipCenter = CGPoint(
                                x: min(max(value.location.x, pipFrame.width / 2 + 16),
                                       geo.size.width - pipFrame.width / 2 - 16),
                                y: min(max(value.location.y, pipFrame.height / 2 + 112),
                                       geo.size.height - pipFrame.height / 2 - 224))
                        }
                        .onEnded { _ in
                            guard var center = pipCenter else { return }
                            let left = pipFrame.width / 2 + 16
                            let right = geo.size.width - pipFrame.width / 2 - 16
                            let top = pipFrame.height / 2 + 112
                            let bottom = geo.size.height - pipFrame.height / 2 - 224
                            if abs(center.x - left) < 28 { center.x = left }
                            if abs(center.x - right) < 28 { center.x = right }
                            if abs(center.y - top) < 28 { center.y = top }
                            if abs(center.y - bottom) < 28 { center.y = bottom }
                            withAnimation(.easeOut(duration: 0.2)) {
                                pipCenter = center
                            }
                        })
                }
                VStack(spacing: 0) {
                    topBar
                    Spacer()
                    if showModeToast {
                        Text(L("Dual capture is video only"))
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .background(.black.opacity(0.55), in: Capsule())
                            .padding(.bottom, 12)
                    }
                    if let errorMessage = model.errorMessage {
                        Text(errorMessage)
                            .font(.caption)
                            .foregroundStyle(.white)
                            .multilineTextAlignment(.center)
                            .padding(10)
                            .background(.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 10))
                            .padding(.horizontal, 24)
                            .padding(.bottom, 12)
                    }
                    if model.isRecording {
                        HStack {
                            Spacer()
                            Button {
                                model.flashOn = torchOn
                                model.capturePhoto(mainIsBack: mainIsBack)
                            } label: {
                                Circle()
                                    .fill(.white)
                                    .frame(width: 44, height: 44)
                                    .overlay(Circle().strokeBorder(.white.opacity(0.6), lineWidth: 3).padding(-4))
                            }
                            .padding(.trailing, 28)
                            .padding(.bottom, 10)
                        }
                    }
                    VStack(spacing: 0) {
                        zoomPills
                        modeStrip
                        controls
                    }
                    .padding(.top, 14)
                    .background(.black.opacity(0.45))
                }
            }
            .background(.black)
        }
        .ignoresSafeArea()
        .background(.black)
        .statusBarHidden(true)
        .onAppear {
            model.pipEnabled = pipEnabled
            model.targetMaxDimension = is4K ? 3840 : 1920
            model.targetFPS = Double(fps)
            model.start()
            model.fetchLatestThumbnail()
        }
        .onDisappear { model.stop() }
        .onChange(of: model.isRecording) { recording in
            recordStart = recording ? Date() : nil
        }
        .onChange(of: showGallery) { showing in
            if !showing { model.fetchLatestThumbnail() }
        }
        .onChange(of: scenePhase) { phase in
            if phase == .active { model.fetchLatestThumbnail() }
        }
        .sheet(isPresented: $showSettings) {
            SettingsView()
        }
        .fullScreenCover(isPresented: $showGallery) {
            let assets = GalleryCache.shared.assets
            if assets.isEmpty {
                DualGalleryView()
            } else {
                MediaViewerView(assets: assets, startIndex: assets.count - 1)
            }
        }
    }

    private func applyFormat() {
        model.applyQuality(maxDimension: is4K ? 3840 : 1920, fps: Double(fps))
    }

    private var formatPicker: some View {
        VStack(spacing: 14) {
            HStack {
                Text(L("Format"))
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                Spacer()
                Button {
                    showFormat = false
                } label: {
                    Image(systemName: "chevron.down")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white.opacity(0.9))
                        .frame(width: 36, height: 36)
                }
            }
            HStack(spacing: 10) {
                Text(L("Resolution"))
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.7))
                    .frame(width: 52, alignment: .leading)
                ForEach([false, true], id: \.self) { option in
                    Button {
                        is4K = option
                        if !option && fps == 24 { fps = 30 }
                        applyFormat()
                    } label: {
                        Text(option ? "4K" : L("HD"))
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(is4K == option ? .yellow : .white)
                            .padding(.horizontal, 18)
                            .padding(.vertical, 8)
                            .background(is4K == option ? .white.opacity(0.18) : .white.opacity(0.08),
                                        in: Capsule())
                    }
                }
                Spacer()
            }
            HStack(spacing: 10) {
                Text(L("Frame Rate"))
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.7))
                    .frame(width: 52, alignment: .leading)
                ForEach([24, 30, 60, 120], id: \.self) { option in
                    Button {
                        fps = option
                        if option == 24 { is4K = true }
                        applyFormat()
                    } label: {
                        Text("\(option)")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(fps == option ? .yellow : .white)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 8)
                            .background(fps == option ? .white.opacity(0.18) : .white.opacity(0.08),
                                        in: Capsule())
                    }
                }
                Spacer()
            }
            if pipEnabled && (is4K || fps > 60) {
                Text(L("Dual capture may step down to fit the hardware budget."))
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.6))
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity)
    }

    private func captureWithTimer() {
        model.flashOn = torchOn
        guard timerSeconds > 0 else {
            model.capturePhoto(mainIsBack: mainIsBack)
            return
        }
        countdown = timerSeconds
        func tick() {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                guard let current = countdown else { return }
                if current <= 1 {
                    countdown = nil
                    model.capturePhoto(mainIsBack: mainIsBack)
                } else {
                    countdown = current - 1
                    AudioServicesPlaySystemSound(1057)
                    tick()
                }
            }
        }
        tick()
    }

    private func pipFrame(in size: CGSize, width: CGFloat, height: CGFloat) -> CGRect {
        let center = pipCenter ?? CGPoint(x: size.width - width / 2 - 16,
                                          y: 112 + height / 2)
        return CGRect(x: center.x - width / 2, y: center.y - height / 2,
                      width: width, height: height)
    }

    private var topBar: some View {
        VStack(spacing: 0) {
            HStack {
                Button {
                    torchOn.toggle()
                    model.setTorch(on: torchOn)
                    model.flashOn = torchOn
                } label: {
                    Image(systemName: torchOn ? "bolt.fill" : "bolt.slash.fill")
                        .foregroundStyle(torchOn ? .yellow : .white.opacity(0.9))
                        .frame(width: 44, height: 44)
                }
                Spacer()
                if model.isRecording, let recordStart {
                    TimelineView(.periodic(from: recordStart, by: 1)) { context in
                        let elapsed = Int(context.date.timeIntervalSince(recordStart))
                        HStack(spacing: 6) {
                            Circle().fill(.red).frame(width: 8, height: 8)
                            Text(String(format: "%02d:%02d", elapsed / 60, elapsed % 60))
                                .font(.callout.monospacedDigit().weight(.semibold))
                                .foregroundStyle(.white)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(.white.opacity(0.9), in: Capsule())
                    }
                } else if model.isComposing {
                    HStack(spacing: 6) {
                        ProgressView().tint(.white)
                        Text(L("Composing…"))
                            .font(.caption)
                            .foregroundStyle(.white)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(.black.opacity(0.45), in: Capsule())
                } else {
                    Button {
                        withAnimation(.easeInOut(duration: 0.25)) {
                            showControls.toggle()
                        }
                    } label: {
                        Image(systemName: showControls ? "chevron.down" : "chevron.up")
                            .font(.headline)
                            .foregroundStyle(.white.opacity(0.9))
                            .frame(width: 44, height: 44)
                    }
                }
                Spacer()
                Button {
                    showSettings = true
                } label: {
                    Image(systemName: "gearshape")
                        .foregroundStyle(.white.opacity(0.9))
                        .frame(width: 44, height: 44)
                }
            }
            .padding(.horizontal, 12)
            .padding(.top, 52)
            if showControls && !model.isRecording {
                HStack(spacing: 36) {
                    Button {
                        timerSeconds = timerSeconds == 0 ? 3 : (timerSeconds == 3 ? 10 : 0)
                    } label: {
                        VStack(spacing: 3) {
                            Image(systemName: "timer")
                            Text(timerSeconds == 0 ? L("Off") : "\(timerSeconds)s")
                                .font(.caption2)
                        }
                        .foregroundStyle(timerSeconds > 0 ? .yellow : .white.opacity(0.9))
                    }
                    Button {
                        pipEnabled.toggle()
                        if !pipEnabled, !mainIsBack, zoom < 1 {
                            zoom = 1; zoomBase = 1; model.currentZoom = 1
                        }
                        model.setPipEnabled(pipEnabled)
                    } label: {
                        VStack(spacing: 3) {
                            Image(systemName: "rectangle.on.rectangle")
                            Text(pipEnabled ? L("Dual On") : L("Dual Off"))
                                .font(.caption2)
                        }
                        .foregroundStyle(pipEnabled ? .yellow : .white.opacity(0.9))
                    }
                    Button {
                        withAnimation(.easeInOut(duration: 0.25)) {
                            showFormat.toggle()
                        }
                    } label: {
                        VStack(spacing: 3) {
                            Image(systemName: "video")
                            Text("\(is4K ? "4K" : L("HD")) · \(fps)")
                                .font(.caption2)
                        }
                        .foregroundStyle(.white.opacity(0.9))
                    }
                    Button {
                        showGrid.toggle()
                    } label: {
                        VStack(spacing: 3) {
                            Image(systemName: "grid")
                            Text(showGrid ? L("On") : L("Off"))
                                .font(.caption2)
                        }
                        .foregroundStyle(showGrid ? .yellow : .white.opacity(0.9))
                    }
                }
                .padding(.vertical, 10)
                .transition(.opacity.combined(with: .move(edge: .top)))
                if showFormat {
                    formatPicker
                        .transition(.opacity.combined(with: .move(edge: .top)))
                }
            }
        }
        .background(.black.opacity(0.45))
        .animation(.easeInOut(duration: 0.25), value: showFormat)
    }

    private var zoomPills: some View {
        HStack(spacing: 4) {
            ForEach((!mainIsBack && !pipEnabled) ? [CGFloat(1)] : [CGFloat(0.5), 1, 2, 5],
                    id: \.self) { factor in
                Button {
                    zoom = factor
                    zoomBase = factor
                    if pipEnabled && factor == 0.5 {
                        model.setBackLens(.builtInUltraWideCamera)
                    } else {
                        if pipEnabled {
                            model.setBackLens(.builtInWideAngleCamera)
                        }
                        model.setZoom(factor, animated: true)
                    }
                } label: {
                    Text(factor == 0.5 ? ".5" : factor == 1 ? "1×"
                         : String(format: "%.0f", factor))
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(
                            (factor == 0.5 ? zoom < 0.75
                             : factor == 1 ? zoom >= 0.75 && zoom < 1.5
                             : factor == 2 ? zoom >= 1.5 && zoom < 3.5
                             : zoom >= 3.5) ? .yellow : .white)
                        .frame(width: 34, height: 34)
                        .background(.black.opacity(0.45), in: Circle())
                }
            }
        }
        .padding(.bottom, 14)
    }

    private func flashModeBlur() {
        withAnimation(.easeIn(duration: 0.12)) { modeBlur = true }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) {
            withAnimation(.easeOut(duration: 0.35)) {
                modeBlur = false
            }
        }
    }

    private var modeStrip: some View {
        HStack(spacing: 26) {
            ForEach([L("Slow Motion"), L("Video"), L("Photo"), L("Portrait")], id: \.self) { mode in
                Button {
                    if mode != L("Portrait") {
                        flashModeBlur()
                    }
                    if mode == L("Video") {
                        let wasSlow = isSlowMotion
                        isPhotoMode = false
                        isSlowMotion = false
                        model.slowMotion = false
                        if wasSlow {
                            model.applyQuality(
                                maxDimension: is4K ? 3840 : 1920,
                                fps: Double(fps))
                        }
                    } else if mode == L("Slow Motion") {
                        isPhotoMode = false
                        isSlowMotion = true
                        pipEnabled = false
                        model.setPipEnabled(false)
                        if zoom < 1 { zoom = 1; zoomBase = 1; model.currentZoom = 1 }
                        mainIsBack = true
                        model.noteSwap(mainIsBack: true)
                        model.slowMotion = true
                        model.applyQuality(maxDimension: 1920, fps: 240)
                    } else if mode == L("Photo") {
                        let wasSlow = isSlowMotion
                        isPhotoMode = true
                        isSlowMotion = false
                        model.slowMotion = false
                        pipEnabled = false
                        if !mainIsBack, zoom < 1 {
                            zoom = 1; zoomBase = 1; model.currentZoom = 1
                        }
                        model.setPipEnabled(false)
                        if wasSlow {
                            model.applyQuality(
                                maxDimension: is4K ? 3840 : 1920,
                                fps: Double(fps))
                        }
                    } else {
                        showModeToast = true
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) {
                            showModeToast = false
                        }
                    }
                } label: {
                    Text(mode.uppercased())
                        .font(.caption.weight(.semibold))
                        .foregroundStyle((isSlowMotion ? mode == L("Slow Motion")
                                          : isPhotoMode ? mode == L("Photo")
                                          : mode == L("Video"))
                                         ? .yellow : .white.opacity(0.75))
                }
            }
        }
        .padding(.bottom, 18)
    }

    private var controls: some View {
        HStack {
            Button {
                showGallery = true
            } label: {
                ZStack {
                    RoundedRectangle(cornerRadius: 8)
                        .fill(.white.opacity(0.18))
                    if let thumbnail = model.thumbnail {
                        Image(uiImage: thumbnail)
                            .resizable()
                            .scaledToFill()
                    } else {
                        Image(systemName: "photo.on.rectangle")
                            .foregroundStyle(.white)
                    }
                }
                .frame(width: 44, height: 44)
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(.white, lineWidth: 1.5))
            }
            Spacer()
            Button {
                if isPhotoMode {
                    captureWithTimer()
                } else {
                    model.toggleRecording()
                }
            } label: {
                ZStack {
                    Circle()
                        .strokeBorder(.white, lineWidth: 5)
                        .frame(width: 76, height: 76)
                    RoundedRectangle(cornerRadius: model.isRecording ? 7 : 33, style: .continuous)
                        .fill(isPhotoMode ? .white : .red)
                        .frame(width: model.isRecording ? 34 : 66,
                               height: model.isRecording ? 34 : 66)
                }
            }
            .disabled(!model.isReady && !model.isRecording)
            .opacity(model.isReady || model.isRecording ? 1 : 0.4)
            .accessibilityLabel(model.isRecording ? L("Stop recording") : L("Start recording"))
            Spacer()
            Button {
                // Single mode reconfigures the session on swap; cover it
                // with the same blur as a mode switch.
                if !pipEnabled {
                    flashModeBlur()
                    // Stock resets to 1x on a front/back swap; carrying
                    // .5x/5x across would desync pills from the preview.
                    zoom = 1; zoomBase = 1; model.currentZoom = 1
                }
                mainIsBack.toggle()
                model.noteSwap(mainIsBack: mainIsBack)
            } label: {
                Image(systemName: "arrow.triangle.2.circlepath.camera.fill")
                    .font(.title3)
                    .foregroundStyle(.white)
                    .frame(width: 44, height: 44)
                    .background(.white.opacity(0.18), in: Circle())
            }
            .accessibilityLabel(L("Swap cameras"))
        }
        .padding(.horizontal, 34)
        .padding(.bottom, 34)
    }
}


/// In-app gallery of recorded videos, without leaving the tool.
private struct SettingsView: View {
    @AppStorage("dualcam.soundRecord") private var soundRecord = true
    @AppStorage("dualcam.soundPhoto") private var soundPhoto = true
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationStack {
            Form {
                Section(L("Sounds")) {
                    Toggle(L("Recording Sound"), isOn: $soundRecord)
                    Toggle(L("Shutter Sound"), isOn: $soundPhoto)
                }
            }
            .navigationTitle(L("Settings"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(L("Done")) { dismiss() }
                }
            }
        }
        .presentationDetents([.medium])
    }
}

private let thumbCacheManager = PHCachingImageManager()

private struct GalleryThumb: View {
    let asset: PHAsset
    @State private var image: UIImage?
    var body: some View {
        Color.gray.opacity(0.18)
            .overlay {
                if let image {
                    Image(uiImage: image).resizable().scaledToFill()
                }
            }
            .clipped()
        .onAppear {
            guard image == nil else { return }
            let options = PHImageRequestOptions()
            options.deliveryMode = .opportunistic
            options.resizeMode = .fast
            options.isNetworkAccessAllowed = true
            thumbCacheManager.requestImage(
                for: asset,
                targetSize: CGSize(width: 200, height: 200),
                contentMode: .aspectFill,
                options: options) { img, _ in
                if let img { DispatchQueue.main.async { image = img } }
            }
        }
    }
}

private final class GalleryCache: NSObject, PHPhotoLibraryChangeObserver {
    static let shared = GalleryCache()
    static let changedNotification = Notification.Name("GalleryCacheChanged")
    var assets: [PHAsset] = []
    override init() {
        super.init()
        PHPhotoLibrary.shared().register(self)
    }
    func photoLibraryDidChange(_ changeInstance: PHChange) {
        refresh()
        DispatchQueue.main.async {
            NotificationCenter.default.post(
                name: GalleryCache.changedNotification, object: nil)
        }
    }
    func refresh() {
        DispatchQueue.global(qos: .userInitiated).async {
            let options = PHFetchOptions()
            options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: true)]
            let result = PHAsset.fetchAssets(with: options)
            var found: [PHAsset] = []
            found.reserveCapacity(result.count)
            result.enumerateObjects { asset, _, _ in found.append(asset) }
            DispatchQueue.main.async { self.assets = found }
        }
    }
}


private final class GalleryCell: UICollectionViewCell {
    static let reuseID = "GalleryCell"
    private let imageView = UIImageView()
    private let durationLabel = UILabel()
    private let checkView = UIImageView()
    private var representedID: String?
    override init(frame: CGRect) {
        super.init(frame: frame)
        imageView.contentMode = .scaleAspectFill
        imageView.clipsToBounds = true
        imageView.backgroundColor = UIColor(white: 0.92, alpha: 1)
        imageView.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(imageView)
        NSLayoutConstraint.activate([
            imageView.topAnchor.constraint(equalTo: contentView.topAnchor),
            imageView.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),
            imageView.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            imageView.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
        ])
        durationLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .semibold)
        durationLabel.textColor = .white
        durationLabel.backgroundColor = UIColor.black.withAlphaComponent(0.45)
        durationLabel.layer.cornerRadius = 8
        durationLabel.clipsToBounds = true
        durationLabel.textAlignment = .center
        durationLabel.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(durationLabel)
        NSLayoutConstraint.activate([
            durationLabel.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -5),
            durationLabel.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -5),
            durationLabel.widthAnchor.constraint(greaterThanOrEqualToConstant: 36),
            durationLabel.heightAnchor.constraint(equalToConstant: 17),
        ])
        checkView.translatesAutoresizingMaskIntoConstraints = false
        checkView.tintColor = .systemYellow
        contentView.addSubview(checkView)
        NSLayoutConstraint.activate([
            checkView.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -5),
            checkView.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -5),
            checkView.widthAnchor.constraint(equalToConstant: 24),
            checkView.heightAnchor.constraint(equalToConstant: 24),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }
    override func prepareForReuse() {
        super.prepareForReuse()
        representedID = nil
        imageView.image = nil
    }
    func configure(asset: PHAsset, selecting: Bool, isSelected: Bool) {
        representedID = asset.localIdentifier
        durationLabel.isHidden = asset.mediaType != .video
        if asset.mediaType == .video {
            let total = Int(asset.duration)
            durationLabel.text = String(format: "%d:%02d", total / 60, total % 60)
        }
        checkView.isHidden = !selecting
        if selecting {
            checkView.image = UIImage(systemName: isSelected
                ? "checkmark.circle.fill" : "circle")
            checkView.tintColor = isSelected ? .systemYellow : .white
        }
        contentView.alpha = 1
        let options = PHImageRequestOptions()
        options.deliveryMode = .opportunistic
        options.resizeMode = .fast
        options.isNetworkAccessAllowed = true
        thumbCacheManager.requestImage(
            for: asset,
            targetSize: CGSize(width: 240, height: 240),
            contentMode: .aspectFill,
            options: options) { [weak self] image, _ in
            guard let self, self.representedID == asset.localIdentifier,
                  let image else { return }
            DispatchQueue.main.async { self.imageView.image = image }
        }
    }
}

private struct GalleryCollectionView: UIViewRepresentable {
    let assets: [PHAsset]
    let columns: Int
    let selecting: Bool
    let selected: Set<String>
    let onTap: (Int) -> Void
    var onDelete: (Int) -> Void = { _ in }
    var onFavorite: (Int) -> Void = { _ in }
    var onShare: (Int) -> Void = { _ in }
    var onCopy: (Int) -> Void = { _ in }
    var onDuplicate: (Int) -> Void = { _ in }
    var onHide: (Int) -> Void = { _ in }
    var bottomInset: CGFloat = 0

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> UICollectionView {
        let layout = UICollectionViewFlowLayout()
        layout.minimumInteritemSpacing = 2
        layout.minimumLineSpacing = 2
        let view = UICollectionView(frame: .zero, collectionViewLayout: layout)
        view.backgroundColor = .white
        view.dataSource = context.coordinator
        view.delegate = context.coordinator
        view.prefetchDataSource = context.coordinator
        view.scrollsToTop = false
        view.register(GalleryCell.self, forCellWithReuseIdentifier: GalleryCell.reuseID)
        context.coordinator.collectionView = view
        return view
    }

    func updateUIView(_ view: UICollectionView, context: Context) {
        let coordinator = context.coordinator
        let assetsChanged = coordinator.assets.count != assets.count
            || coordinator.assets.last?.localIdentifier != assets.last?.localIdentifier
            || coordinator.assets.first?.localIdentifier != assets.first?.localIdentifier
        let selectionChanged = coordinator.parent.selecting != selecting
            || coordinator.parent.selected != selected
        coordinator.parent = self
        coordinator.assets = assets
        if abs(view.contentInset.bottom - bottomInset) > 0.5 {
            view.contentInset.bottom = bottomInset
            view.verticalScrollIndicatorInsets.bottom = bottomInset
            if bottomInset > 0, !assets.isEmpty {
                DispatchQueue.main.async {
                    view.scrollToItem(
                        at: IndexPath(item: assets.count - 1, section: 0),
                        at: .bottom, animated: true)
                }
            }
        }
        if let layout = view.collectionViewLayout as? UICollectionViewFlowLayout {
            let width = view.bounds.width > 0 ? view.bounds.width : UIScreen.main.bounds.width
            let side = (width - CGFloat(columns - 1) * 2) / CGFloat(columns)
            if abs(layout.itemSize.width - side) > 0.5 {
                layout.itemSize = CGSize(width: side, height: side)
                layout.invalidateLayout()
            }
        }
        if assetsChanged {
            view.reloadData()
            if assets.count > columns * 8 {
                DispatchQueue.main.async {
                    view.scrollToItem(at: IndexPath(item: assets.count - 1, section: 0),
                                      at: .bottom, animated: false)
                }
            }
        } else if selectionChanged {
            view.reloadData()
        }
    }

    final class Coordinator: NSObject, UICollectionViewDataSource,
                             UICollectionViewDelegate, UICollectionViewDataSourcePrefetching {
        var parent: GalleryCollectionView
        var assets: [PHAsset] = []
        weak var collectionView: UICollectionView?
        init(_ parent: GalleryCollectionView) { self.parent = parent }
        func collectionView(_ view: UICollectionView,
                            numberOfItemsInSection section: Int) -> Int {
            assets.count
        }
        func collectionView(_ view: UICollectionView,
                            cellForItemAt indexPath: IndexPath) -> UICollectionViewCell {
            let cell = view.dequeueReusableCell(
                withReuseIdentifier: GalleryCell.reuseID, for: indexPath) as! GalleryCell
            let asset = assets[indexPath.item]
            cell.configure(asset: asset,
                           selecting: parent.selecting,
                           isSelected: parent.selected.contains(asset.localIdentifier))
            return cell
        }
        func collectionView(_ view: UICollectionView,
                            didSelectItemAt indexPath: IndexPath) {
            parent.onTap(indexPath.item)
        }
        func collectionView(_ view: UICollectionView,
                            contextMenuConfigurationForItemAt indexPath: IndexPath,
                            point: CGPoint) -> UIContextMenuConfiguration? {
            guard assets.indices.contains(indexPath.item) else { return nil }
            let asset = assets[indexPath.item]
            let index = indexPath.item
            return UIContextMenuConfiguration(identifier: nil, previewProvider: {
                let preview = UIViewController()
                let imageView = UIImageView()
                imageView.contentMode = .scaleAspectFill
                imageView.clipsToBounds = true
                imageView.frame = CGRect(x: 0, y: 0, width: 320, height: 420)
                preview.view = imageView
                preview.preferredContentSize = CGSize(width: 320, height: 420)
                let options = PHImageRequestOptions()
                options.deliveryMode = .highQualityFormat
                options.isNetworkAccessAllowed = true
                PHImageManager.default().requestImage(
                    for: asset,
                    targetSize: CGSize(width: 800, height: 1050),
                    contentMode: .aspectFill,
                    options: options) { image, _ in
                    DispatchQueue.main.async { imageView.image = image }
                }
                return preview
            }) { _ in
                UIMenu(children: [
                    UIMenu(options: .displayInline, children: [
                        UIAction(title: "拷贝",
                                 image: UIImage(systemName: "doc.on.doc")) { _ in
                            self.parent.onCopy(index)
                        },
                        UIAction(title: "复制",
                                 image: UIImage(systemName: "plus.square.on.square")) { _ in
                            self.parent.onDuplicate(index)
                        },
                        UIAction(title: "隐藏",
                                 image: UIImage(systemName: "eye.slash")) { _ in
                            self.parent.onHide(index)
                        },
                    ]),
                    UIAction(title: "共享",
                             image: UIImage(systemName: "square.and.arrow.up")) { _ in
                        self.parent.onShare(index)
                    },
                    UIAction(title: asset.isFavorite ? "取消收藏" : "收藏",
                             image: UIImage(systemName: asset.isFavorite
                                            ? "heart.slash" : "heart")) { _ in
                        self.parent.onFavorite(index)
                    },
                    UIAction(title: "删除",
                             image: UIImage(systemName: "trash"),
                             attributes: .destructive) { _ in
                        self.parent.onDelete(index)
                    },
                ])
            }
        }
        func collectionView(_ view: UICollectionView,
                            prefetchItemsAt indexPaths: [IndexPath]) {
            let toCache = indexPaths.compactMap {
                assets.indices.contains($0.item) ? assets[$0.item] : nil
            }
            thumbCacheManager.startCachingImages(
                for: toCache,
                targetSize: CGSize(width: 240, height: 240),
                contentMode: .aspectFill, options: nil)
        }
        func collectionView(_ view: UICollectionView,
                            cancelPrefetchingForItemsAt indexPaths: [IndexPath]) {
            let toStop = indexPaths.compactMap {
                assets.indices.contains($0.item) ? assets[$0.item] : nil
            }
            thumbCacheManager.stopCachingImages(
                for: toStop,
                targetSize: CGSize(width: 240, height: 240),
                contentMode: .aspectFill, options: nil)
        }
    }
}

private struct DualGalleryView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var assets: [PHAsset] = []
    @State private var thumbnails: [String: UIImage] = [:]
    @State private var viewingIndex: Int?
    @AppStorage("dualcam.galleryColumns") private var columns = 3
    @State private var pinchBase = 3
    @State private var selecting = false
    @State private var selected: Set<String> = []
    @State private var shareItems: [Any]?
    @State private var showFavoritesOnly = false
    @State private var positioned = false
    @State private var windowCount = 300

    init() {
        _assets = State(initialValue: GalleryCache.shared.assets)
    }

    private var displayed: [PHAsset] {
        showFavoritesOnly ? assets.filter(\.isFavorite) : assets
    }

    var body: some View {
        NavigationStack {
            GalleryCollectionView(
                assets: displayed,
                columns: min(max(columns, 2), 6),
                selecting: selecting,
                selected: selected,
                onTap: { index in
                    let asset = displayed[index]
                    if selecting {
                        if selected.contains(asset.localIdentifier) {
                            selected.remove(asset.localIdentifier)
                        } else {
                            selected.insert(asset.localIdentifier)
                        }
                    } else {
                        viewingIndex = index
                    }
                },
                onDelete: { index in deleteAssets([displayed[index]]) },
                onFavorite: { index in toggleFavorite(displayed[index]) },
                onShare: { index in shareAssets([displayed[index]]) },
                onCopy: { index in copyAsset(displayed[index]) },
                onDuplicate: { index in duplicateAsset(displayed[index]) },
                onHide: { index in hideAsset(displayed[index]) },
                bottomInset: selecting ? 8 : 0)
            .safeAreaInset(edge: .top) {
                VStack(alignment: .leading, spacing: 8) {
                    Text(L("Library"))
                        .font(.largeTitle.bold())
                        .foregroundStyle(.black)
                    if let first = displayed.first?.creationDate,
                       let last = displayed.last?.creationDate {
                        Text("\(first.formatted(date: .abbreviated, time: .omitted)) – \(last.formatted(date: .abbreviated, time: .omitted))")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.black.opacity(0.75))
                    }
                    Picker("", selection: $showFavoritesOnly) {
                        Text(L("All")).tag(false)
                        Text(L("Favorites")).tag(true)
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 200)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .background(.white.opacity(0.92))
            }
            .simultaneousGesture(MagnificationGesture()
                .onChanged { value in
                    let target = Int((Double(pinchBase) / Double(value)).rounded())
                    columns = min(max(target, 2), 6)
                }
                .onEnded { _ in pinchBase = columns })
            .background(.white)
            .navigationTitle("")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(.white, for: .navigationBar)
            .toolbarColorScheme(.light, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        dismiss()
                    } label: {
                        Image(systemName: "xmark")
                            .foregroundStyle(.black)
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button(selecting ? L("Cancel") : L("Select")) {
                        selecting.toggle()
                        if !selecting { selected = [] }
                    }
                    .foregroundStyle(.black)
                }
            }
            .safeAreaInset(edge: .bottom) {
                if selecting {
                    HStack {
                        Button { shareSelected() } label: {
                            Image(systemName: "square.and.arrow.up")
                                .font(.title3)
                        }
                        .disabled(selected.isEmpty)
                        Spacer()
                        Text(selected.isEmpty ? L("Select Items")
                             : String(format: L("%d Selected"), selected.count))
                            .font(.subheadline.weight(.semibold))
                        Spacer()
                        Button { deleteSelected() } label: {
                            Image(systemName: "trash")
                                .font(.title3)
                        }
                        .disabled(selected.isEmpty)
                    }
                    .foregroundStyle(.black)
                    .padding(.horizontal, 22)
                    .padding(.vertical, 14)
                    .background(.white.opacity(0.95))
                }
            }
            .sheet(isPresented: Binding(
                get: { shareItems != nil },
                set: { if !$0 { shareItems = nil } })) {
                if let shareItems {
                    ShareSheet(items: shareItems)
                }
            }
            .onAppear {
                load()
            }
            .onReceive(NotificationCenter.default.publisher(
                for: GalleryCache.changedNotification)) { _ in
                load()
            }
            .fullScreenCover(item: Binding(
                get: { viewingIndex.map { GalleryIndex(value: $0) } },
                set: { viewingIndex = $0?.value })) { item in
                MediaViewerView(assets: displayed, startIndex: item.value)
            }
        }
    }

    private func deleteAssets(_ targets: [PHAsset]) {
        guard !targets.isEmpty else { return }
        let ids = Set(targets.map(\.localIdentifier))
        PHPhotoLibrary.shared().performChanges {
            PHAssetChangeRequest.deleteAssets(targets as NSArray)
        } completionHandler: { success, _ in
            guard success else { return }
            DispatchQueue.main.async {
                assets.removeAll { ids.contains($0.localIdentifier) }
                GalleryCache.shared.assets.removeAll { ids.contains($0.localIdentifier) }
            }
        }
    }

    private func toggleFavorite(_ asset: PHAsset) {
        PHPhotoLibrary.shared().performChanges {
            PHAssetChangeRequest(for: asset).isFavorite = !asset.isFavorite
        } completionHandler: { success, _ in
            if success { DispatchQueue.main.async { load() } }
        }
    }

    private func deleteSelected() {
        let targets = assets.filter { selected.contains($0.localIdentifier) }
        guard !targets.isEmpty else { return }
        PHPhotoLibrary.shared().performChanges {
            PHAssetChangeRequest.deleteAssets(targets as NSArray)
        } completionHandler: { success, _ in
            guard success else { return }
            DispatchQueue.main.async {
                assets.removeAll { selected.contains($0.localIdentifier) }
                selected = []
                selecting = false
            }
        }
    }

    private func shareSelected() {
        shareAssets(assets.filter { selected.contains($0.localIdentifier) })
    }

    private func copyAsset(_ asset: PHAsset) {
        let options = PHImageRequestOptions()
        options.deliveryMode = .highQualityFormat
        options.isNetworkAccessAllowed = true
        PHImageManager.default().requestImage(
            for: asset, targetSize: PHImageManagerMaximumSize,
            contentMode: .aspectFit, options: options) { image, info in
            let degraded = (info?[PHImageResultIsDegradedKey] as? Bool) ?? false
            if let image, !degraded {
                DispatchQueue.main.async { UIPasteboard.general.image = image }
            }
        }
    }

    private func duplicateAsset(_ asset: PHAsset) {
        let options = PHImageRequestOptions()
        options.deliveryMode = .highQualityFormat
        options.isNetworkAccessAllowed = true
        PHImageManager.default().requestImageDataAndOrientation(
            for: asset, options: options) { data, _, _, _ in
            guard let data else { return }
            PHPhotoLibrary.shared().performChanges {
                PHAssetCreationRequest.forAsset()
                    .addResource(with: .photo, data: data, options: nil)
            } completionHandler: { success, _ in
                if success { DispatchQueue.main.async { self.load() } }
            }
        }
    }

    private func hideAsset(_ asset: PHAsset) {
        PHPhotoLibrary.shared().performChanges {
            PHAssetChangeRequest(for: asset).isHidden = true
        } completionHandler: { success, _ in
            if success { DispatchQueue.main.async { self.load() } }
        }
    }

    private func shareAssets(_ targets: [PHAsset]) {
        guard !targets.isEmpty else { return }
        var items: [Any] = []
        let group = DispatchGroup()
        for asset in targets {
            group.enter()
            if asset.mediaType == .video {
                let options = PHVideoRequestOptions()
                options.isNetworkAccessAllowed = true
                PHImageManager.default().requestAVAsset(forVideo: asset, options: options) { avAsset, _, _ in
                    if let url = (avAsset as? AVURLAsset)?.url { items.append(url) }
                    group.leave()
                }
            } else {
                let options = PHImageRequestOptions()
                options.deliveryMode = .highQualityFormat
                options.isNetworkAccessAllowed = true
                PHImageManager.default().requestImage(
                    for: asset,
                    targetSize: PHImageManagerMaximumSize,
                    contentMode: .aspectFit,
                    options: options) { image, info in
                    let degraded = (info?[PHImageResultIsDegradedKey] as? Bool) ?? false
                    if let image, !degraded { items.append(image) }
                    if !degraded { group.leave() }
                }
            }
        }
        group.notify(queue: .main) {
            if !items.isEmpty { shareItems = items }
        }
    }

    private func durationText(_ duration: TimeInterval) -> String {
        let total = Int(duration.rounded())
        return String(format: "%d:%02d", total / 60, total % 60)
    }

    private func load() {
        PHPhotoLibrary.requestAuthorization(for: .readWrite) { status in
            guard status == .authorized || status == .limited else { return }
            let options = PHFetchOptions()
            options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: true)]
            let result = PHAsset.fetchAssets(with: options)
            var found: [PHAsset] = []
            result.enumerateObjects { asset, _, _ in found.append(asset) }
            DispatchQueue.main.async {
                assets = found
            }
        }
    }
}

private struct GalleryIndex: Identifiable {
    let value: Int
    var id: Int { value }
}

private struct MediaViewerView: View {
    @State private var assets: [PHAsset]
    @State private var index: Int
    @State private var dragOffset: CGFloat = 0
    @State private var editing = false
    @State private var immersive = false
    @State private var showInfo = false
    @State private var shareItems: [Any]?
    @State private var thumbnails: [String: UIImage] = [:]
    @State private var isFavorite = false
    @Environment(\.dismiss) private var dismiss

    init(assets: [PHAsset], startIndex: Int) {
        _assets = State(initialValue: assets)
        _index = State(initialValue: startIndex)
    }

    private var current: PHAsset? {
        assets.indices.contains(index) ? assets[index] : nil
    }

    var body: some View {
        ZStack {
            (immersive ? Color.black : Color.white).ignoresSafeArea()
                .animation(.easeInOut(duration: 0.28), value: immersive)
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 0) {
                    ForEach(Array(assets.enumerated()),
                            id: \.element.localIdentifier) { page, asset in
                        Group {
                            if asset.mediaType == .video {
                                DualPlayerView(asset: asset)
                            } else {
                                PhotoPageView(asset: asset, immersive: immersive) {
                                    withAnimation(.easeInOut(duration: 0.25)) { immersive.toggle() }
                                }
                            }
                        }
                        .containerRelativeFrame([.horizontal, .vertical])
                        .id(page)
                    }
                }
                .scrollTargetLayout()
            }
            .scaleEffect(immersive ? 1 : 0.94)
            .offset(y: immersive ? 0 : -34)
            .animation(.easeInOut(duration: 0.28), value: immersive)
            .scrollTargetBehavior(.paging)
            .scrollPosition(id: Binding(
                get: { index },
                set: { if let value = $0 { index = value } }))
            .offset(y: dragOffset)
            .opacity(Double(1 - min(abs(dragOffset) / CGFloat(500), CGFloat(0.6))))
            .simultaneousGesture(DragGesture(minimumDistance: 24)
                .onChanged { value in
                    if value.translation.height > 0,
                       abs(value.translation.height) > abs(value.translation.width) * 1.5 {
                        dragOffset = value.translation.height
                    }
                }
                .onEnded { value in
                    if value.translation.height > 110 {
                        dismiss()
                    } else {
                        withAnimation(.easeOut(duration: 0.2)) { dragOffset = 0 }
                    }
                })
            if !immersive {
                chrome
                    .transition(.opacity)
            }
        }
        .statusBarHidden(immersive)
        .onAppear {
            loadThumbnails()
            syncFavorite()
        }
        .onChange(of: index) { _ in
            syncFavorite()
        }
        .sheet(isPresented: $editing) {
            if let current {
                PhotoEditorView(asset: current)
            }
        }
        .sheet(isPresented: Binding(
            get: { shareItems != nil },
            set: { if !$0 { shareItems = nil } })) {
            if let shareItems {
                ShareSheet(items: shareItems)
            }
        }
        .sheet(isPresented: $showInfo) {
            if let current {
                infoSheet(asset: current)
            }
        }
    }

    private func syncFavorite() {
        guard let current else { return }
        let fresh = PHAsset.fetchAssets(
            withLocalIdentifiers: [current.localIdentifier], options: nil).firstObject
        if let fresh {
            assets[index] = fresh
            isFavorite = fresh.isFavorite
        }
    }

    private var chrome: some View {
        VStack(spacing: 0) {
            // top gradient placeholder
            HStack {
                chromeButton("chevron.left") { dismiss() }
                    .background(.white.opacity(0.85), in: Circle())
                Spacer()
                if let date = current?.creationDate {
                    VStack(spacing: 1) {
                        Text(date, format: .dateTime.month().day())
                            .font(.subheadline.weight(.semibold))
                        Text(date, format: .dateTime.hour().minute())
                            .font(.caption2)
                            .foregroundStyle(.black.opacity(0.6))
                    }
                    .foregroundStyle(.black)
                    .padding(.horizontal, 30)
                    .padding(.vertical, 7)
                    .background(.white.opacity(0.85), in: Capsule())
                }
                Spacer()
                Color.clear.frame(width: 44, height: 44)
            }
            .padding(.horizontal, 14)
            .padding(.top, 8)
            Spacer()
                .allowsHitTesting(false)
            filmstrip
            HStack {
                chromeButton("square.and.arrow.up") { shareCurrent() }
                    .background(.white.opacity(0.9), in: Circle())
                Spacer()
                HStack(spacing: 34) {
                    chromeButton(isFavorite ? "heart.fill" : "heart") {
                        toggleFavorite()
                    }
                    chromeButton("info.circle") { showInfo = true }
                    if current?.mediaType == .image {
                        chromeButton("slider.horizontal.3") { editing = true }
                    }
                }
                .padding(.horizontal, 24)
                .padding(.vertical, 6)
                .background(.white.opacity(0.9), in: Capsule())
                Spacer()
                chromeButton("trash") { deleteCurrent() }
                    .background(.white.opacity(0.9), in: Circle())
            }
            .padding(.horizontal, 18)
            .padding(.top, 12)
            .padding(.bottom, 26)
        }
    }

    private func chromeButton(_ icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.title3)
                .foregroundStyle(.black)
                .frame(width: 44, height: 44)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
    }

    private var filmstrip: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 4) {
                    ForEach(Array(assets.enumerated())
                        .filter { abs($0.offset - index) <= 30 },
                        id: \.element.localIdentifier) { page, asset in
                        Button {
                            withAnimation { index = page }
                        } label: {
                            Group {
                                if let image = thumbnails[asset.localIdentifier] {
                                    Image(uiImage: image)
                                        .resizable()
                                        .scaledToFill()
                                } else {
                                    Color.white.opacity(0.1)
                                }
                            }
                            .frame(width: page == index ? 44 : 32, height: 44)
                            .clipShape(RoundedRectangle(cornerRadius: 5))
                            .overlay(
                                RoundedRectangle(cornerRadius: 5)
                                    .strokeBorder(.black, lineWidth: page == index ? 2 : 0))
                        }
                        .buttonStyle(.plain)
                        .id(page)
                    }
                }
                .padding(.horizontal, 14)
            }
            .onAppear {
                proxy.scrollTo(index, anchor: .center)
            }
            .onChange(of: index) { newIndex in
                withAnimation { proxy.scrollTo(newIndex, anchor: .center) }
                loadThumbnails()
            }
        }
        .frame(height: 48)
    }

    private func infoSheet(asset: PHAsset) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(L("Info"))
                .font(.headline)
                .foregroundStyle(.white)
            if let date = asset.creationDate {
                infoRow(L("Date"), date.formatted(date: .long, time: .shortened))
            }
            infoRow(L("Dimensions"), "\(asset.pixelWidth) × \(asset.pixelHeight)")
            if asset.mediaType == .video {
                infoRow(L("Duration"),
                        String(format: "%d:%02d", Int(asset.duration) / 60, Int(asset.duration) % 60))
            }
            Spacer()
        }
        .padding(22)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.black)
        .presentationDetents([.height(240)])
    }

    private func infoRow(_ label: String, _ value: String) -> some View {
        HStack {
            Text(label).foregroundStyle(.white.opacity(0.6))
            Spacer()
            Text(value).foregroundStyle(.white)
        }
        .font(.subheadline)
    }

    private func loadThumbnails() {
        let lo = max(0, index - 30)
        let hi = min(assets.count, index + 31)
        for asset in assets[lo..<hi] where thumbnails[asset.localIdentifier] == nil {
            PHImageManager.default().requestImage(
                for: asset,
                targetSize: CGSize(width: 120, height: 120),
                contentMode: .aspectFill,
                options: nil) { image, _ in
                if let image {
                    DispatchQueue.main.async {
                        thumbnails[asset.localIdentifier] = image
                    }
                }
            }
        }
    }

    private func toggleFavorite() {
        guard let current else { return }
        let target = !isFavorite
        isFavorite = target
        PHPhotoLibrary.shared().performChanges {
            PHAssetChangeRequest(for: current).isFavorite = target
        } completionHandler: { success, _ in
            if !success {
                DispatchQueue.main.async { isFavorite = !target }
            }
        }
    }

    private func shareCurrent() {
        guard let current else { return }
        if current.mediaType == .video {
            let options = PHVideoRequestOptions()
            options.isNetworkAccessAllowed = true
            PHImageManager.default().requestAVAsset(forVideo: current, options: options) { avAsset, _, _ in
                if let url = (avAsset as? AVURLAsset)?.url {
                    DispatchQueue.main.async { shareItems = [url] }
                }
            }
        } else {
            let options = PHImageRequestOptions()
            options.deliveryMode = .highQualityFormat
            options.isNetworkAccessAllowed = true
            PHImageManager.default().requestImage(
                for: current,
                targetSize: PHImageManagerMaximumSize,
                contentMode: .aspectFit,
                options: options) { image, info in
                let degraded = (info?[PHImageResultIsDegradedKey] as? Bool) ?? false
                if let image, !degraded {
                    DispatchQueue.main.async { shareItems = [image] }
                }
            }
        }
    }

    private func deleteCurrent() {
        guard let current else { return }
        PHPhotoLibrary.shared().performChanges {
            PHAssetChangeRequest.deleteAssets([current] as NSArray)
        } completionHandler: { success, _ in
            guard success else { return }
            DispatchQueue.main.async {
                assets.remove(at: index)
                if assets.isEmpty {
                    dismiss()
                } else if index >= assets.count {
                    index = assets.count - 1
                }
            }
        }
    }
}

private struct ShareSheet: UIViewControllerRepresentable {
    let items: [Any]
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }
    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

private struct PhotoEditorView: View {
    let asset: PHAsset
    @Environment(\.dismiss) private var dismiss
    @State private var original: UIImage?
    @State private var rotation = 0
    @State private var filterIndex = 0
    @State private var saved = false

    private let filterNames = ["Original", "Vivid", "Mono", "Warm"]

    var body: some View {
        NavigationStack {
            VStack(spacing: 18) {
                ZStack {
                    Color.black
                    if let preview {
                        Image(uiImage: preview)
                            .resizable()
                            .scaledToFit()
                    } else {
                        ProgressView().tint(.white)
                    }
                }
                .frame(maxHeight: .infinity)
                HStack(spacing: 12) {
                    ForEach(Array(filterNames.enumerated()), id: \.offset) { idx, name in
                        Button {
                            filterIndex = idx
                        } label: {
                            Text(L(name))
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(filterIndex == idx ? .yellow : .white)
                                .padding(.horizontal, 16)
                                .padding(.vertical, 8)
                                .background(filterIndex == idx ? .white.opacity(0.18) : .white.opacity(0.08),
                                            in: Capsule())
                        }
                    }
                }
                Button {
                    rotation = (rotation + 1) % 4
                } label: {
                    Label(L("Rotate"), systemImage: "rotate.right")
                        .foregroundStyle(.white)
                }
                if saved {
                    Text(L("Saved as a new photo"))
                        .font(.caption)
                        .foregroundStyle(.green)
                }
            }
            .padding(.bottom, 20)
            .background(.black)
            .navigationTitle(L("Edit"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(.black, for: .navigationBar)
            .toolbarColorScheme(.dark, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button(L("Cancel")) { dismiss() }
                        .foregroundStyle(.white)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button(L("Save")) { save() }
                        .foregroundStyle(.yellow)
                        .disabled(preview == nil)
                }
            }
            .onAppear(perform: load)
        }
    }

    private var preview: UIImage? {
        guard let original else { return nil }
        var image = original
        for _ in 0..<rotation { image = image.rotated90() }
        return image.filtered(index: filterIndex)
    }

    private func load() {
        let options = PHImageRequestOptions()
        options.deliveryMode = .highQualityFormat
        options.isNetworkAccessAllowed = true
        PHImageManager.default().requestImage(
            for: asset,
            targetSize: PHImageManagerMaximumSize,
            contentMode: .aspectFit,
            options: options) { result, info in
            let degraded = (info?[PHImageResultIsDegradedKey] as? Bool) ?? false
            if let result, !degraded {
                DispatchQueue.main.async { original = result }
            }
        }
    }

    private func save() {
        guard let preview, let data = preview.jpegData(compressionQuality: 0.95) else { return }
        PHPhotoLibrary.shared().performChanges {
            let request = PHAssetCreationRequest.forAsset()
            request.addResource(with: .photo, data: data, options: nil)
        } completionHandler: { success, _ in
            if success {
                DispatchQueue.main.async {
                    saved = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { dismiss() }
                }
            }
        }
    }
}

private extension UIImage {
    func rotated90() -> UIImage {
        let size = CGSize(width: self.size.height, height: self.size.width)
        return UIGraphicsImageRenderer(size: size).image { context in
            context.cgContext.translateBy(x: size.width / 2, y: size.height / 2)
            context.cgContext.rotate(by: .pi / 2)
            draw(in: CGRect(x: -self.size.width / 2, y: -self.size.height / 2,
                            width: self.size.width, height: self.size.height))
        }
    }

    func filtered(index: Int) -> UIImage {
        guard index > 0, let ci = CIImage(image: self) else { return self }
        let filter: CIFilter?
        switch index {
        case 1:
            filter = CIFilter(name: "CIColorControls", parameters: [
                kCIInputImageKey: ci, kCIInputSaturationKey: 1.4, kCIInputContrastKey: 1.08])
        case 2:
            filter = CIFilter(name: "CIPhotoEffectMono", parameters: [kCIInputImageKey: ci])
        default:
            filter = CIFilter(name: "CITemperatureAndTint", parameters: [
                kCIInputImageKey: ci,
                "inputNeutral": CIVector(x: 6500, y: 0),
                "inputTargetNeutral": CIVector(x: 5000, y: 0)])
        }
        guard let output = filter?.outputImage,
              let cg = CIContext().createCGImage(output, from: output.extent) else { return self }
        return UIImage(cgImage: cg, scale: scale, orientation: imageOrientation)
    }
}

private struct LivePhotoRepresentable: UIViewRepresentable {
    let livePhoto: PHLivePhoto
    func makeUIView(context: Context) -> PHLivePhotoView {
        let view = PHLivePhotoView()
        view.livePhoto = livePhoto
        view.contentMode = .scaleAspectFit
        return view
    }
    func updateUIView(_ view: PHLivePhotoView, context: Context) {
        view.livePhoto = livePhoto
    }
}

private struct PhotoPageView: View {
    let asset: PHAsset
    var immersive: Bool = true
    var onTap: () -> Void = {}
    @State private var image: UIImage?
    @State private var livePhoto: PHLivePhoto?
    @State private var scale: CGFloat = 1
    @State private var baseScale: CGFloat = 1

    var body: some View {
        ZStack {
            if immersive { Color.black }
            if let livePhoto {
                LivePhotoRepresentable(livePhoto: livePhoto)
                    .onTapGesture { onTap() }
            } else if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFit()
                    .clipShape(RoundedRectangle(cornerRadius: 24))
                    .scaleEffect(scale)
                    .gesture(MagnificationGesture()
                        .onChanged { value in
                            scale = min(max(baseScale * value, 1), 5)
                        }
                        .onEnded { _ in baseScale = scale })
                    .onTapGesture { onTap() }
                    .onTapGesture(count: 2) {
                        withAnimation(.easeInOut(duration: 0.25)) {
                            scale = scale > 1 ? 1 : 2.5
                            baseScale = scale
                        }
                    }
            } else {
                ProgressView().tint(.white)
            }
        }
        .onAppear {
            if asset.mediaSubtypes.contains(.photoLive) {
                let liveOptions = PHLivePhotoRequestOptions()
                liveOptions.deliveryMode = .highQualityFormat
                liveOptions.isNetworkAccessAllowed = true
                PHImageManager.default().requestLivePhoto(
                    for: asset,
                    targetSize: CGSize(width: 1200, height: 1800),
                    contentMode: .aspectFit,
                    options: liveOptions) { result, _ in
                    if let result {
                        DispatchQueue.main.async { livePhoto = result }
                    }
                }
            }
            let options = PHImageRequestOptions()
            options.deliveryMode = .opportunistic
            options.isNetworkAccessAllowed = true
            PHImageManager.default().requestImage(
                for: asset,
                targetSize: CGSize(width: 1200, height: 1800),
                contentMode: .aspectFit,
                options: options) { result, _ in
                if let result {
                    DispatchQueue.main.async { image = result }
                }
            }
        }
    }
}

extension PHAsset: @retroactive Identifiable {
    public var id: String { localIdentifier }
}

private struct DualPlayerView: View {
    let asset: PHAsset
    @Environment(\.dismiss) private var dismiss
    @State private var player: AVPlayer?

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if let player {
                VideoPlayer(player: player)
                    .ignoresSafeArea()
            } else {
                ProgressView().tint(.white)
            }
            VStack {
                HStack {
                    Spacer()
                    Button {
                        dismiss()
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.title2)
                            .foregroundStyle(.white.opacity(0.85))
                            .padding(16)
                    }
                }
                Spacer()
            }
        }
        .onAppear {
            let options = PHVideoRequestOptions()
            options.isNetworkAccessAllowed = true
            options.deliveryMode = .highQualityFormat
            options.version = .current
            PHImageManager.default().requestAVAsset(forVideo: asset, options: options) { avAsset, _, _ in
                DispatchQueue.main.async {
                    if let avAsset {
                        player = AVPlayer(playerItem: AVPlayerItem(asset: avAsset))
                        player?.play()
                    }
                }
            }
        }
        .onDisappear { player?.pause() }
    }
}


/// Instruction carrying everything the PiP compositor needs, including the
/// layer transforms (in top-left-origin render coordinates) for both
/// tracks and the PiP rectangle to round.
private final class PipInstruction: NSObject, AVVideoCompositionInstructionProtocol {
    let timeRange: CMTimeRange
    let enablePostProcessing = false
    let containsTweening = false
    let requiredSourceTrackIDs: [NSValue]?
    let passthroughTrackID: CMPersistentTrackID = kCMPersistentTrackID_Invalid
    let mainTrackID: CMPersistentTrackID
    let pipTrackID: CMPersistentTrackID
    let mainTransform: CGAffineTransform
    let pipTransform: CGAffineTransform
    let mainNaturalHeight: CGFloat
    let pipNaturalHeight: CGFloat
    let pipRect: CGRect
    let renderSize: CGSize

    init(timeRange: CMTimeRange, mainTrackID: CMPersistentTrackID, pipTrackID: CMPersistentTrackID,
         mainTransform: CGAffineTransform, pipTransform: CGAffineTransform,
         mainNaturalHeight: CGFloat, pipNaturalHeight: CGFloat,
         pipRect: CGRect, renderSize: CGSize) {
        self.timeRange = timeRange
        self.mainTrackID = mainTrackID
        self.pipTrackID = pipTrackID
        self.mainTransform = mainTransform
        self.pipTransform = pipTransform
        self.mainNaturalHeight = mainNaturalHeight
        self.pipNaturalHeight = pipNaturalHeight
        self.pipRect = pipRect
        self.renderSize = renderSize
        self.requiredSourceTrackIDs = [NSNumber(value: mainTrackID), NSNumber(value: pipTrackID)]
        super.init()
    }
}

/// Composites main + PiP frames with rounded PiP corners to match the
/// preview. Layer-instruction transforms use a top-left origin; Core
/// Image uses bottom-left, so each transform is conjugated by a Y flip.
private final class PipCompositor: NSObject, AVVideoCompositing {
    private let context = CIContext()
    private let queue = DispatchQueue(label: "dualcam.compositor")

    var sourcePixelBufferAttributes: [String: Any]? {
        [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
    }
    var requiredPixelBufferAttributesForRenderContext: [String: Any] {
        [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
    }

    func renderContextChanged(_ newRenderContext: AVVideoCompositionRenderContext) {}

    func startRequest(_ request: AVAsynchronousVideoCompositionRequest) {
        queue.async {
            guard let instruction = request.videoCompositionInstruction as? PipInstruction,
                  let mainBuffer = request.sourceFrame(byTrackID: instruction.mainTrackID),
                  let pipBuffer = request.sourceFrame(byTrackID: instruction.pipTrackID),
                  let output = request.renderContext.newPixelBuffer()
            else {
                request.finish(with: NSError(domain: "DualCam", code: -1))
                return
            }
            func ciTransform(_ transform: CGAffineTransform, sourceHeight: CGFloat) -> CGAffineTransform {
                let flipSource = CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: sourceHeight)
                let flipRender = CGAffineTransform(a: 1, b: 0, c: 0, d: -1,
                                                   tx: 0, ty: instruction.renderSize.height)
                return flipSource.concatenating(transform).concatenating(flipRender)
            }
            let mainImage = CIImage(cvPixelBuffer: mainBuffer)
                .transformed(by: ciTransform(instruction.mainTransform,
                                             sourceHeight: instruction.mainNaturalHeight))
            let pipImage = CIImage(cvPixelBuffer: pipBuffer)
                .transformed(by: ciTransform(instruction.pipTransform,
                                             sourceHeight: instruction.pipNaturalHeight))
            let cropRect = CGRect(x: instruction.pipRect.minX,
                                  y: instruction.renderSize.height - instruction.pipRect.maxY,
                                  width: instruction.pipRect.width,
                                  height: instruction.pipRect.height)
            let mask = CIFilter(name: "CIRoundedRectangleGenerator", parameters: [
                kCIInputExtentKey: CIVector(cgRect: cropRect),
                "inputRadius": 36.0,
                kCIInputColorKey: CIColor.white,
            ])?.outputImage
            let blended = CIFilter(name: "CIBlendWithMask", parameters: [
                kCIInputImageKey: pipImage.cropped(to: cropRect),
                kCIInputBackgroundImageKey: mainImage,
                kCIInputMaskImageKey: mask as Any,
            ])?.outputImage ?? mainImage
            self.context.render(blended,
                                to: output,
                                bounds: CGRect(origin: .zero, size: instruction.renderSize),
                                colorSpace: CGColorSpaceCreateDeviceRGB())
            request.finish(withComposedVideoFrame: output)
        }
    }

    func cancelAllPendingVideoCompositionRequests() {}
}


private final class FakeLiveDelegate: NSObject, AVCaptureFileOutputRecordingDelegate {
    private let done: () -> Void
    init(done: @escaping () -> Void) { self.done = done }
    func fileOutput(_ output: AVCaptureFileOutput,
                    didFinishRecordingTo outputFileURL: URL,
                    from connections: [AVCaptureConnection],
                    error: Error?) {
        done()
    }
}

private final class PhotoCaptureDelegate: NSObject, AVCapturePhotoCaptureDelegate {
    private let completion: (UIImage?, URL?) -> Void
    private let liveURL: URL?
    private var image: UIImage?
    private var photoDone = false
    private var liveDone: Bool
    private var retained: PhotoCaptureDelegate?
    init(liveURL: URL?, completion: @escaping (UIImage?, URL?) -> Void) {
        self.liveURL = liveURL
        self.completion = completion
        self.liveDone = liveURL == nil
        super.init()
        retained = self
    }
    func photoOutput(_ output: AVCapturePhotoOutput,
                     didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        image = photo.fileDataRepresentation().flatMap(UIImage.init(data:))
        photoDone = true
        finishIfReady()
    }
    func photoOutput(_ output: AVCapturePhotoOutput,
                     didFinishProcessingLivePhotoToMovieFileAt outputFileURL: URL,
                     duration: CMTime, photoDisplayTime: CMTime,
                     resolvedSettings: AVCaptureResolvedPhotoSettings, error: Error?) {
        liveDone = true
        finishIfReady()
    }
    private func finishIfReady() {
        guard photoDone, liveDone else { return }
        completion(image, liveURL)
        retained = nil
    }
}


private struct GridOverlay: View {
    var body: some View {
        GeometryReader { geo in
            Path { path in
                for i in 1...2 {
                    let x = geo.size.width * CGFloat(i) / 3
                    path.move(to: CGPoint(x: x, y: 0))
                    path.addLine(to: CGPoint(x: x, y: geo.size.height))
                    let y = geo.size.height * CGFloat(i) / 3
                    path.move(to: CGPoint(x: 0, y: y))
                    path.addLine(to: CGPoint(x: geo.size.width, y: y))
                }
            }
            .stroke(.white.opacity(0.35), lineWidth: 0.5)
        }
    }
}
