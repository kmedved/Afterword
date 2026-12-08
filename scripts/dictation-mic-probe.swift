// Reports whether a process is running audio input right now, straight from CoreAudio (the same
// state behind the menu bar's microphone indicator), plus whether any process is using the
// default input device. For the G1 "no stuck microphone" checks.
//
//   swift scripts/dictation-mic-probe.swift <pid>
import CoreAudio
import Foundation

func property<T>(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector, _ initial: T) -> T? {
    var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    var value = initial
    var size = UInt32(MemoryLayout<T>.size)
    return AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr ? value : nil
}

let pid = pid_t(CommandLine.arguments.dropFirst().first ?? "") ?? 0
var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyTranslatePIDToProcessObject, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
var processObject = AudioObjectID(kAudioObjectUnknown)
var size = UInt32(MemoryLayout<AudioObjectID>.size)
var qualifier = pid
let status = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, UInt32(MemoryLayout<pid_t>.size), &qualifier, &size, &processObject)
let processInput: String
if status == noErr, processObject != kAudioObjectUnknown {
    let running: UInt32 = property(processObject, kAudioProcessPropertyIsRunningInput, 0) ?? 0
    processInput = running != 0 ? "running" : "stopped"
} else {
    processInput = "no audio process object"
}
let defaultInput: AudioObjectID = property(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultInputDevice, 0) ?? 0
let somewhere: UInt32 = property(defaultInput, kAudioDevicePropertyDeviceIsRunningSomewhere, 0) ?? 0
print("pid \(pid) input: \(processInput); default input device \(defaultInput) running somewhere: \(somewhere != 0)")
