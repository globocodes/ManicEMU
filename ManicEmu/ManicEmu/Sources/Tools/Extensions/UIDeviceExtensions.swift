//
//  UIDeviceExtensions.swift
//  ManicEmu
//
//  Created by Aoshuang Lee on 2024/12/25.
//  Copyright © 2024 Manic EMU. All rights reserved.
//
// SPDX-License-Identifier: AGPL-3.0-or-later

import UIKit
import CoreHaptics
import Haptica
import AudioToolbox.AudioServices
import ARKit
import Metal
import Device

enum PerformanceTier {
    case low    // A10 and below (iPhone 7 / iPad 6th gen, iPhone9,x / iPad7,x)
    case normal // A11–A14/M1 (iPhone 8–12 / iPad Air 4–Pro 2021, iPhone13,x / iPad13,x)
    case high   // A15–A18 / M2–M3 (below iPhone 17 / iPad Pro M4)
    case ultra  // A19 / M4 and newer (iPhone18,x / iPad16,x)
}

extension UIDevice {
    static func generateHaptic(style: HapticFeedbackStyle = .soft) {
        if supportsHaptics {
            Haptic.impact(style).generate()
        } else {
            AudioServicesPlaySystemSound(1130)
        }
    }
    
    static func generateAchievementHaptic() {
        let achievementPattern: [LegacyNote] = [
            // 开场强烈震动
            .haptic(.impact(.heavy)),
            .wait(0.1),
            .haptic(.impact(.rigid)),

            // 节奏庆祝（三连击）
            .wait(0.15),
            .haptic(.impact(.medium)),
            .wait(0.1),
            .haptic(.impact(.medium)),
            .wait(0.1),
            .haptic(.impact(.medium)),

            // 收尾轻快感
            .wait(0.2),
            .haptic(.impact(.light)),
            .wait(0.05),
            .haptic(.impact(.soft))
        ]
        Haptic.play(achievementPattern)
    }
    
    static var supportsHaptics: Bool {
        CHHapticEngine.capabilitiesForHardware().supportsHaptics
    }
    
    static var isLandscape: Bool {
        UIDevice.currentOrientation == .landscapeLeft || UIDevice.currentOrientation == .landscapeRight
    }
    
    static var isPortrait: Bool {
        !isLandscape
    }
    
    static var isPadMini: Bool {
        if UIDevice.isPad {
            switch Device.version(detectSimulator: true) {
            case .iPadMini,
                 .iPadMini2,
                 .iPadMini3,
                 .iPadMini4,
                 .iPadMini5,
                 .iPadMini6,
                 .iPadMini7:
                return true
            default:
                return false
            }
        }
        return false
    }
    
    static var isSmallScreenPhone: Bool {
        return Device.size().rawValue < Size.screen5_8Inch.rawValue
    }
    
    static var isProMaxPhone: Bool {
        return isPhone && Device.size().rawValue >= Size.screen6_3Inch.rawValue
    }
    
    static func isFullScreenIPad(window: UIWindow) -> Bool {
        guard isPad else { return false }
        return window.bounds.equalTo(window.screen.bounds)
    }
    
    static func isWindowAppIPad(window: UIWindow) -> Bool {
        guard isPad else { return false }
        return !window.bounds.equalTo(window.screen.bounds)
    }
    
    static var currentOrientation: UIInterfaceOrientation {
        UIWindow.applicationWindow?.windowScene?.interfaceOrientation ?? .portrait
    }
    static var hasNotch: Bool {
        switch Device.version(detectSimulator: true) {
        case .iPhoneX,
             .iPhoneXS,
             .iPhoneXS_Max,
             .iPhoneXR,
             .iPhone11,
             .iPhone11Pro,
             .iPhone11Pro_Max,
             .iPhone12Mini,
             .iPhone12,
             .iPhone12Pro,
             .iPhone12Pro_Max,
             .iPhone13Mini,
             .iPhone13,
             .iPhone13Pro,
             .iPhone13Pro_Max,
             .iPhone14,
             .iPhone14Plus,
             .iPhone16e,
             .iPhone17e:
            return true
        default:
            return false
        }
    }
    
    static var hasDynamicIsland: Bool {
        Device.hasDynamicIsland
    }
    
    private static var mtlDevice: MTLDevice? = MTLCreateSystemDefaultDevice()
    
    var hasA9ProcessorOrBetter: Bool {
        // ARKit is only supported by devices with an A9 processor or better, according to the documentation.
        // https://developer.apple.com/documentation/arkit/arconfiguration/2923553-issupported
        return ARConfiguration.isSupported
    }
    
    var hasA11ProcessorOrBetter: Bool {
        guard let mtlDevice = UIDevice.mtlDevice else { return false }
        return mtlDevice.supportsFeatureSet(.iOS_GPUFamily4_v1) // iOS GPU Family 4 = A11 GPU
    }
    
    var hasA15ProcessorOrBetter: Bool {
        guard let mtlDevice = UIDevice.mtlDevice else { return false }
        return mtlDevice.supportsFamily(.apple8) // Apple 8 = A15/A16/M2 GPU
    }
    
    static var isPhone: Bool {
        if Device.isPhone(detectSimulator: true) || Device.isPod(detectSimulator: true) {
            return true
        }
        return false
    }
    
    static var isPad: Bool {
        if Device.isPad(detectSimulator: true) {
            return true
        }
        return false
    }
    
    static var isMac: Bool { ProcessInfo.processInfo.isiOSAppOnMac }
    
    static var deviceInfo: String {
        return "Device:\(Device.version())\nVersion:\(UIDevice.current.systemVersion)"
    }
    
    static var isDarkMode: Bool {
        UIWindow.applicationWindow?.traitCollection.userInterfaceStyle == .dark
    }
    
    static var isIOS15: Bool {
        if #available(iOS 16.0, tvOS 16.0, *) {
            return false
        } else {
           return true
        }
    }
    
    /// `uname` / simulator model id, e.g. `iPhone18,2`.
    private static var machineIdentifier: String {
        #if targetEnvironment(simulator)
        if let id = ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"] {
            return id
        }
        #endif
        var systemInfo = utsname()
        uname(&systemInfo)
        return withUnsafePointer(to: &systemInfo.machine) {
            $0.withMemoryRebound(to: CChar.self, capacity: 1) {
                String(cString: $0)
            }
        }
    }
    
    static var performanceTier: PerformanceTier {
        if isMac {
            return .ultra
        }
        
        let id = machineIdentifier
        let family: String
        let digits: Substring
        if id.hasPrefix("iPhone") {
            family = "iPhone"
            digits = id.dropFirst(6)
        } else if id.hasPrefix("iPad") {
            family = "iPad"
            digits = id.dropFirst(4)
        } else if id.hasPrefix("iPod") {
            return .low
        } else {
            return performanceTierFromMetal
        }
        
        guard let comma = digits.firstIndex(of: ","),
              let major = Int(digits[..<comma]) else {
            return performanceTierFromMetal
        }
        
        if family == "iPhone" {
            if major <= 9 { return .low }
            if major <= 13 { return .normal }
            if major < 18 { return .high }
            return .ultra
        }
        
        // iPad16,1–2 = mini (A17 Pro); 16,3+ = M4 Pro/Air
        if major <= 7 { return .low }
        if major <= 13 { return .normal }
        if major < 16 { return .high }
        if major == 16 {
            let minor = Int(digits[digits.index(after: comma)...]) ?? 0
            return minor >= 3 ? .ultra : .high
        }
        return .ultra
    }
    
    /// Used when `hw.machine` is missing or unparseable (simulator host, unknown id).
    private static var performanceTierFromMetal: PerformanceTier {
        guard let mtlDevice else { return .low }
        if mtlDevice.supportsFamily(.apple8) { return .high }
        if mtlDevice.supportsFamily(.apple4) { return .normal }
        return .low
    }
}

extension Device {
    static public func isPhone(detectSimulator: Bool = true) -> Bool {
        return type(detectSimulator: detectSimulator) == .iPhone
    }
}

