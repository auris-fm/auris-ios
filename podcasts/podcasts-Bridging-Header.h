//
//  Use this file to import your target's public headers that you would like to expose to Swift.
//
//  SJCommonUtils, SJMediaMetadataHelper, MNAVChapterReader and VoiceBoostN moved into the
//  Modules package (SJUtils, MNAVChapters, VoiceBoostN) and are imported as Swift modules now.
//  What remains here is the Auris voice/ASR surface that still lives in the app target.
//

#include "VoiceControl/WakeWord/WakeWordDetector.h"
#import "VoiceControl/IntentRouter/Native/LlmBridge.h"
#import "VoiceControl/Audio/SafeVadCreation.h"
@import SherpaOnnxC;  // sherpa-onnx C API (SenseVoice + Canary Flash backends)
