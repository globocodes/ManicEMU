//
//  ExtraKey.swift
//  ManicEmu
//
//  Created by Daiuno on 2025/7/16.
//  Copyright © 2025 Manic EMU. All rights reserved.
//
// SPDX-License-Identifier: AGPL-3.0-or-later

enum ExtraKey: String {
    case ndsSystemMode
    case wfc
    case isAnalog
    case rdpPlugin
    case deadZone
    case psxRenderer
    case achievementsUser
    case enableAchievements
    case achievementsHardcore
    case saveStateCore
    case rumble
    case gameSortType
    case gameSortOrder
    case achievementsProgress
    case alwaysShowProgress
    case cheevosSubsetId
    case tvStandard
    case snesVRAM
    case airPlayScaling
    case airPlayLayout
    /// Manic MP: app setting "AirPlay 720p Stream" (ask the external screen for its smallest mode at or above 1280x720)
    case airPlayLowRes
    /// Manic MP: app setting "AirPlay Audio Buffer" (RetroArch audio_latency in ms for a launch with an external screen connected; 96, 200 or 320)
    case airPlayAudioBuffer
    case pspRenderer
    case globalAchievements
    case globalHardcore
    case microphone
    case pspTexture
    case manualPage
    case manualFileName
    case manualScaleFactor
    case manulDestination
    case nesPalette
    case triggerProID
    case forceFullSkin
    case enableManufacturerFilter
    case PSPGameCode
    case dolphinGameID
    case cheatSort
    case flexBackground
    case shaderConfig
    case tvType
    case leftDifficulty
    case rightDifficulty
    case pspConfig
    case screenScaling
    case j2meScreenSize
    case j2meScreenRotate
    case coreConfigs
    case skinSoundEffects
    case jitType
    case biosName
    case pretendoConfig
    case identifier
    case regions
    case isArticBaseHomeMenu
    case isPSPPBPGame
    case pspPBPGamePath
    case gameTypeCategory
    case globalCoreConfigs
    case manufacturerOrder
    case emulationAccuracy
    case gamehackingBookMark
    case steamGridDBAPIKey
    case landscapeListStyle
    case landscapeShaderToy
    case landscapeBackgroundMusic
    case landscapeSoundEffects
    case gameMetadata
    case hasQueryMetadata
    case hideGameRating
    case rewind
    case nickname
    case joinDate
    case symbianFirmwareCode
    case symbianFirmwareModel
    case symbianOSVer
    case ngageFiles
    case symbianPackages
    /// Manic MP: per-game switch for controller input timing in the Dolphin session log
    case inputDiagnostics
    /// Manic MP: per-game switch that pins every Dolphin setting two netplay peers must share
    case netplaySync
    case wiiController
    case dolphinManicInterpreter
    /// Manic MP: CPU core and clock rate of the last Dolphin session, e.g. "JITARM64 100%"
    case dolphinLastRunMode
    case autoEnableJIT
    case autoEnableJITOnLaunch
}
