//
//  Use this file to import your target's public headers that you would like to expose to Swift.
//  Upstream's vendored helpers (SJCommonUtils, SJMediaMetadataHelper, MNAVChapterReader,
//  VoiceBoostN) moved into SwiftPM modules (SJUtils, VoiceBoostN) — import those in Swift.
//  This header now only exposes the auris voice pipeline's Objective-C surface.
//

#include "VoiceControl/WakeWord/WakeWordDetector.h"
#import "VoiceControl/IntentRouter/Native/LlmBridge.h"
#import "VoiceControl/Audio/SafeVadCreation.h"
@import SherpaOnnxC;  // sherpa-onnx C API (SenseVoice + Canary Flash backends)
