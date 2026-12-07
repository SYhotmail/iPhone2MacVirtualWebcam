// Cam2Mac virtual microphone: a Core Audio AudioServerPlugIn (loaded by coreaudiod).
//
// It publishes two devices that share one ring buffer:
// - "Cam2Mac Microphone" (input, visible): what Zoom, Meet, OBS and other apps record from.
// - "Cam2Mac Microphone Feed" (output, hidden): the Cam2Mac app plays the phone's audio into it.
//
// Both devices run on one clock (48 kHz from a shared host-time anchor), so a frame the feed device writes at
// sample time T is read by the microphone device at sample time T. Each ring slot remembers the sample time it
// holds; the microphone reads silence for slots that weren't written for that time (nothing playing, or the app
// stopped), so stale audio never comes back.
//
// No IPC: the sandboxed app only needs to play audio to a device. 48 kHz, mono, Float32.

#include <CoreAudio/AudioServerPlugIn.h>
#include <mach/mach_time.h>
#include <stdatomic.h>
#include <string.h>

// MARK: - Configuration

#define kSampleRate 48000.0
#define kChannels 1
#define kBytesPerFrame (sizeof(Float32) * kChannels)
/// Frames between zero time stamps (how often the HAL re-anchors its clock).
#define kZeroTimeStampPeriod 16384
/// About 1.4 s at 48 kHz; must exceed the largest gap between the feed's write time and the microphone's read time.
#define kRingFrames 65536

#define kManufacturer CFSTR("Cam2Mac")
#define kMicrophoneName CFSTR("Cam2Mac Microphone")
#define kMicrophoneUID CFSTR("Cam2MacMicrophone_UID")
#define kFeedName CFSTR("Cam2Mac Microphone Feed")
#define kFeedUID CFSTR("Cam2MacMicrophoneFeed_UID")
#define kModelUID CFSTR("Cam2MacMicrophone_ModelUID")

enum {
    kObjectPlugIn = kAudioObjectPlugInObject,
    kObjectMicrophone = 2,
    kObjectMicrophoneStream = 3,
    kObjectFeed = 4,
    kObjectFeedStream = 5,
};

// MARK: - State

static AudioServerPlugInHostRef gHost = NULL;
static atomic_uint gRefCount = 0;
static UInt64 gAnchorHostTime = 0;
static Float64 gHostTicksPerFrame = 0;
static atomic_uint gMicrophoneIOCount = 0;
static atomic_uint gFeedIOCount = 0;

static Float32 gRingSamples[kRingFrames];
/// The sample time each slot holds; -1 when never written.
static Float64 gRingTimes[kRingFrames];

static Boolean IsDevice(AudioObjectID id) { return id == kObjectMicrophone || id == kObjectFeed; }
static Boolean IsStream(AudioObjectID id) { return id == kObjectMicrophoneStream || id == kObjectFeedStream; }
static AudioObjectID StreamOf(AudioObjectID device) { return device == kObjectMicrophone ? kObjectMicrophoneStream : kObjectFeedStream; }
static AudioObjectID DeviceOf(AudioObjectID stream) { return stream == kObjectMicrophoneStream ? kObjectMicrophone : kObjectFeed; }
static Boolean IsInput(AudioObjectID object) { return object == kObjectMicrophone || object == kObjectMicrophoneStream; }

static AudioStreamBasicDescription Format(void) {
    AudioStreamBasicDescription format = {
        .mSampleRate = kSampleRate,
        .mFormatID = kAudioFormatLinearPCM,
        .mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagsNativeEndian | kAudioFormatFlagIsPacked,
        .mBytesPerPacket = kBytesPerFrame,
        .mFramesPerPacket = 1,
        .mBytesPerFrame = kBytesPerFrame,
        .mChannelsPerFrame = kChannels,
        .mBitsPerChannel = 32,
    };
    return format;
}

/// Whether the device's stream lives in `scope` (global and wildcard match both).
static Boolean ScopeMatches(AudioObjectID device, AudioObjectPropertyScope scope) {
    if (scope == kAudioObjectPropertyScopeGlobal || scope == kAudioObjectPropertyScopeWildcard) return true;
    return IsInput(device) ? scope == kAudioObjectPropertyScopeInput : scope == kAudioObjectPropertyScopeOutput;
}

// MARK: - Properties
//
// `Describe` is the single source for every property: it reports the size and, when `outData` isn't NULL, writes
// the value. Unknown properties return kAudioHardwareUnknownPropertyError, which HasProperty turns into false.

#define RETURN_VALUE(type, value) do {                                       \
        *outSize = sizeof(type);                                             \
        if (outData) {                                                       \
            if (capacity < sizeof(type)) return kAudioHardwareBadPropertySizeError; \
            *(type*)outData = (value);                                       \
        }                                                                    \
        return noErr;                                                        \
    } while (0)

#define RETURN_IDS(ids, count) do {                                          \
        UInt32 n = (count);                                                  \
        if (outData) n = n < capacity / sizeof(AudioObjectID) ? n : capacity / sizeof(AudioObjectID); \
        *outSize = n * (UInt32)sizeof(AudioObjectID);                        \
        if (outData && n) memcpy(outData, (ids), *outSize);                  \
        return noErr;                                                        \
    } while (0)

static OSStatus DescribePlugIn(const AudioObjectPropertyAddress* address, UInt32 qualifierSize, const void* qualifier,
                               UInt32 capacity, UInt32* outSize, void* outData) {
    static const AudioObjectID devices[] = { kObjectMicrophone, kObjectFeed };
    switch (address->mSelector) {
        case kAudioObjectPropertyBaseClass: RETURN_VALUE(AudioClassID, kAudioObjectClassID);
        case kAudioObjectPropertyClass: RETURN_VALUE(AudioClassID, kAudioPlugInClassID);
        case kAudioObjectPropertyOwner: RETURN_VALUE(AudioObjectID, kAudioObjectUnknown);
        case kAudioObjectPropertyManufacturer: RETURN_VALUE(CFStringRef, kManufacturer);
        case kAudioObjectPropertyOwnedObjects:
        case kAudioPlugInPropertyDeviceList: RETURN_IDS(devices, 2);
        case kAudioPlugInPropertyBoxList: RETURN_IDS(devices, 0);
        case kAudioPlugInPropertyTranslateUIDToBox: RETURN_VALUE(AudioObjectID, kAudioObjectUnknown);
        case kAudioPlugInPropertyTranslateUIDToDevice: {
            AudioObjectID device = kAudioObjectUnknown;
            if (qualifier && qualifierSize >= sizeof(CFStringRef)) {
                CFStringRef uid = *(const CFStringRef*)qualifier;
                if (uid && CFEqual(uid, kMicrophoneUID)) device = kObjectMicrophone;
                else if (uid && CFEqual(uid, kFeedUID)) device = kObjectFeed;
            }
            RETURN_VALUE(AudioObjectID, device);
        }
        case kAudioPlugInPropertyResourceBundle: RETURN_VALUE(CFStringRef, CFSTR(""));
        default: return kAudioHardwareUnknownPropertyError;
    }
}

static OSStatus DescribeDevice(AudioObjectID device, const AudioObjectPropertyAddress* address,
                               UInt32 capacity, UInt32* outSize, void* outData) {
    Boolean input = IsInput(device);
    AudioObjectID stream = StreamOf(device);
    switch (address->mSelector) {
        case kAudioObjectPropertyBaseClass: RETURN_VALUE(AudioClassID, kAudioObjectClassID);
        case kAudioObjectPropertyClass: RETURN_VALUE(AudioClassID, kAudioDeviceClassID);
        case kAudioObjectPropertyOwner: RETURN_VALUE(AudioObjectID, kObjectPlugIn);
        case kAudioObjectPropertyName: RETURN_VALUE(CFStringRef, input ? kMicrophoneName : kFeedName);
        case kAudioObjectPropertyManufacturer: RETURN_VALUE(CFStringRef, kManufacturer);
        case kAudioDevicePropertyDeviceUID: RETURN_VALUE(CFStringRef, input ? kMicrophoneUID : kFeedUID);
        case kAudioDevicePropertyModelUID: RETURN_VALUE(CFStringRef, kModelUID);
        case kAudioDevicePropertyTransportType: RETURN_VALUE(UInt32, kAudioDeviceTransportTypeVirtual);
        case kAudioDevicePropertyRelatedDevices: RETURN_IDS(&device, 1);
        case kAudioDevicePropertyClockDomain: RETURN_VALUE(UInt32, 0);
        case kAudioDevicePropertyDeviceIsAlive: RETURN_VALUE(UInt32, 1);
        case kAudioDevicePropertyDeviceIsRunning:
            RETURN_VALUE(UInt32, atomic_load(input ? &gMicrophoneIOCount : &gFeedIOCount) > 0);
        case kAudioDevicePropertyDeviceCanBeDefaultDevice:
            // The microphone can be the default input; the hidden feed never becomes a default output.
            RETURN_VALUE(UInt32, input && address->mScope == kAudioObjectPropertyScopeInput);
        case kAudioDevicePropertyDeviceCanBeDefaultSystemDevice: RETURN_VALUE(UInt32, 0);
        case kAudioDevicePropertyLatency: RETURN_VALUE(UInt32, 0);
        case kAudioDevicePropertySafetyOffset: RETURN_VALUE(UInt32, 0);
        case kAudioObjectPropertyOwnedObjects:
        case kAudioDevicePropertyStreams:
            RETURN_IDS(&stream, ScopeMatches(device, address->mScope) ? 1 : 0);
        case kAudioObjectPropertyControlList: RETURN_IDS(&stream, 0);
        case kAudioDevicePropertyNominalSampleRate: RETURN_VALUE(Float64, kSampleRate);
        case kAudioDevicePropertyAvailableNominalSampleRates: {
            AudioValueRange range = { kSampleRate, kSampleRate };
            RETURN_VALUE(AudioValueRange, range);
        }
        case kAudioDevicePropertyIsHidden: RETURN_VALUE(UInt32, !input);
        case kAudioDevicePropertyZeroTimeStampPeriod: RETURN_VALUE(UInt32, kZeroTimeStampPeriod);
        case kAudioDevicePropertyPreferredChannelsForStereo: {
            UInt32 channels[2] = { 1, 1 };
            *outSize = sizeof(channels);
            if (outData) {
                if (capacity < sizeof(channels)) return kAudioHardwareBadPropertySizeError;
                memcpy(outData, channels, sizeof(channels));
            }
            return noErr;
        }
        default: return kAudioHardwareUnknownPropertyError;
    }
}

static OSStatus DescribeStream(AudioObjectID stream, const AudioObjectPropertyAddress* address,
                               UInt32 capacity, UInt32* outSize, void* outData) {
    Boolean input = IsInput(stream);
    switch (address->mSelector) {
        case kAudioObjectPropertyBaseClass: RETURN_VALUE(AudioClassID, kAudioObjectClassID);
        case kAudioObjectPropertyClass: RETURN_VALUE(AudioClassID, kAudioStreamClassID);
        case kAudioObjectPropertyOwner: RETURN_VALUE(AudioObjectID, DeviceOf(stream));
        case kAudioObjectPropertyOwnedObjects: RETURN_IDS(&stream, 0);
        case kAudioStreamPropertyIsActive: RETURN_VALUE(UInt32, 1);
        case kAudioStreamPropertyDirection: RETURN_VALUE(UInt32, input ? 1 : 0);
        case kAudioStreamPropertyTerminalType:
            RETURN_VALUE(UInt32, input ? kAudioStreamTerminalTypeMicrophone : kAudioStreamTerminalTypeSpeaker);
        case kAudioStreamPropertyStartingChannel: RETURN_VALUE(UInt32, 1);
        case kAudioStreamPropertyLatency: RETURN_VALUE(UInt32, 0);
        case kAudioStreamPropertyVirtualFormat:
        case kAudioStreamPropertyPhysicalFormat: RETURN_VALUE(AudioStreamBasicDescription, Format());
        case kAudioStreamPropertyAvailableVirtualFormats:
        case kAudioStreamPropertyAvailablePhysicalFormats: {
            AudioStreamRangedDescription ranged = { Format(), { kSampleRate, kSampleRate } };
            RETURN_VALUE(AudioStreamRangedDescription, ranged);
        }
        default: return kAudioHardwareUnknownPropertyError;
    }
}

static OSStatus Describe(AudioObjectID object, const AudioObjectPropertyAddress* address, UInt32 qualifierSize,
                         const void* qualifier, UInt32 capacity, UInt32* outSize, void* outData) {
    if (!address || !outSize) return kAudioHardwareIllegalOperationError;
    if (object == kObjectPlugIn) return DescribePlugIn(address, qualifierSize, qualifier, capacity, outSize, outData);
    if (IsDevice(object)) return DescribeDevice(object, address, capacity, outSize, outData);
    if (IsStream(object)) return DescribeStream(object, address, capacity, outSize, outData);
    return kAudioHardwareBadObjectError;
}

// MARK: - Driver interface

static HRESULT QueryInterface(void* driver, REFIID uuid, LPVOID* outInterface);
static ULONG AddRef(void* driver);
static ULONG Release(void* driver);

static OSStatus Initialize(AudioServerPlugInDriverRef driver, AudioServerPlugInHostRef host) {
    gHost = host;
    mach_timebase_info_data_t timebase;
    mach_timebase_info(&timebase);
    Float64 ticksPerSecond = 1e9 * (Float64)timebase.denom / (Float64)timebase.numer;
    gHostTicksPerFrame = ticksPerSecond / kSampleRate;
    gAnchorHostTime = mach_absolute_time();
    for (UInt32 index = 0; index < kRingFrames; index++) gRingTimes[index] = -1;
    return noErr;
}

static OSStatus CreateDevice(AudioServerPlugInDriverRef d, CFDictionaryRef description, const AudioServerPlugInClientInfo* client, AudioObjectID* outDevice) {
    return kAudioHardwareUnsupportedOperationError;
}
static OSStatus DestroyDevice(AudioServerPlugInDriverRef d, AudioObjectID device) { return kAudioHardwareUnsupportedOperationError; }
static OSStatus AddDeviceClient(AudioServerPlugInDriverRef d, AudioObjectID device, const AudioServerPlugInClientInfo* client) { return noErr; }
static OSStatus RemoveDeviceClient(AudioServerPlugInDriverRef d, AudioObjectID device, const AudioServerPlugInClientInfo* client) { return noErr; }
static OSStatus PerformDeviceConfigurationChange(AudioServerPlugInDriverRef d, AudioObjectID device, UInt64 action, void* info) { return noErr; }
static OSStatus AbortDeviceConfigurationChange(AudioServerPlugInDriverRef d, AudioObjectID device, UInt64 action, void* info) { return noErr; }

static Boolean HasProperty(AudioServerPlugInDriverRef d, AudioObjectID object, pid_t clientProcess, const AudioObjectPropertyAddress* address) {
    UInt32 size = 0;
    return Describe(object, address, 0, NULL, 0, &size, NULL) == noErr;
}

static OSStatus IsPropertySettable(AudioServerPlugInDriverRef d, AudioObjectID object, pid_t clientProcess, const AudioObjectPropertyAddress* address, Boolean* outSettable) {
    UInt32 size = 0;
    OSStatus status = Describe(object, address, 0, NULL, 0, &size, NULL);
    if (status == noErr && outSettable) *outSettable = false;
    return status;
}

static OSStatus GetPropertyDataSize(AudioServerPlugInDriverRef d, AudioObjectID object, pid_t clientProcess, const AudioObjectPropertyAddress* address,
                                    UInt32 qualifierSize, const void* qualifier, UInt32* outSize) {
    return Describe(object, address, qualifierSize, qualifier, 0, outSize, NULL);
}

static OSStatus GetPropertyData(AudioServerPlugInDriverRef d, AudioObjectID object, pid_t clientProcess, const AudioObjectPropertyAddress* address,
                                UInt32 qualifierSize, const void* qualifier, UInt32 capacity, UInt32* outSize, void* outData) {
    if (!outData) return kAudioHardwareIllegalOperationError;
    return Describe(object, address, qualifierSize, qualifier, capacity, outSize, outData);
}

static OSStatus SetPropertyData(AudioServerPlugInDriverRef d, AudioObjectID object, pid_t clientProcess, const AudioObjectPropertyAddress* address,
                                UInt32 qualifierSize, const void* qualifier, UInt32 size, const void* data) {
    UInt32 ignored = 0;
    OSStatus status = Describe(object, address, qualifierSize, qualifier, 0, &ignored, NULL);
    return status == noErr ? kAudioHardwareUnsupportedOperationError : status;
}

static void NotifyRunningChanged(AudioObjectID device) {
    if (!gHost) return;
    AudioObjectPropertyAddress address = { kAudioDevicePropertyDeviceIsRunning, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
    gHost->PropertiesChanged(gHost, device, 1, &address);
}

static OSStatus StartIO(AudioServerPlugInDriverRef d, AudioObjectID device, UInt32 client) {
    if (!IsDevice(device)) return kAudioHardwareBadObjectError;
    if (atomic_fetch_add(IsInput(device) ? &gMicrophoneIOCount : &gFeedIOCount, 1) == 0) NotifyRunningChanged(device);
    return noErr;
}

static OSStatus StopIO(AudioServerPlugInDriverRef d, AudioObjectID device, UInt32 client) {
    if (!IsDevice(device)) return kAudioHardwareBadObjectError;
    atomic_uint* count = IsInput(device) ? &gMicrophoneIOCount : &gFeedIOCount;
    unsigned int current = atomic_load(count);
    while (current > 0 && !atomic_compare_exchange_weak(count, &current, current - 1)) {}
    if (current == 1) NotifyRunningChanged(device);
    return noErr;
}

/// Both devices share one timeline: whole periods since the anchor taken at Initialize.
static OSStatus GetZeroTimeStamp(AudioServerPlugInDriverRef d, AudioObjectID device, UInt32 client,
                                 Float64* outSampleTime, UInt64* outHostTime, UInt64* outSeed) {
    Float64 ticksPerPeriod = gHostTicksPerFrame * kZeroTimeStampPeriod;
    UInt64 periods = (UInt64)((Float64)(mach_absolute_time() - gAnchorHostTime) / ticksPerPeriod);
    *outSampleTime = (Float64)(periods * kZeroTimeStampPeriod);
    *outHostTime = gAnchorHostTime + (UInt64)((Float64)periods * ticksPerPeriod);
    *outSeed = 1;
    return noErr;
}

static OSStatus WillDoIOOperation(AudioServerPlugInDriverRef d, AudioObjectID device, UInt32 client, UInt32 operation,
                                  Boolean* outWillDo, Boolean* outInPlace) {
    Boolean willDo = IsInput(device) ? operation == kAudioServerPlugInIOOperationReadInput
                                     : operation == kAudioServerPlugInIOOperationWriteMix;
    if (outWillDo) *outWillDo = willDo;
    if (outInPlace) *outInPlace = true;
    return noErr;
}

static OSStatus BeginIOOperation(AudioServerPlugInDriverRef d, AudioObjectID device, UInt32 client, UInt32 operation,
                                 UInt32 frames, const AudioServerPlugInIOCycleInfo* cycle) { return noErr; }

static OSStatus DoIOOperation(AudioServerPlugInDriverRef d, AudioObjectID device, AudioObjectID stream, UInt32 client,
                              UInt32 operation, UInt32 frames, const AudioServerPlugInIOCycleInfo* cycle,
                              void* mainBuffer, void* secondaryBuffer) {
    if (!mainBuffer || !cycle) return noErr;
    Float32* samples = (Float32*)mainBuffer;
    if (device == kObjectFeed && operation == kAudioServerPlugInIOOperationWriteMix) {
        Float64 start = cycle->mOutputTime.mSampleTime;
        for (UInt32 frame = 0; frame < frames; frame++) {
            Float64 time = start + frame;
            UInt64 slot = (UInt64)time % kRingFrames;
            gRingSamples[slot] = samples[frame];
            gRingTimes[slot] = time;
        }
    } else if (device == kObjectMicrophone && operation == kAudioServerPlugInIOOperationReadInput) {
        Float64 start = cycle->mInputTime.mSampleTime;
        for (UInt32 frame = 0; frame < frames; frame++) {
            Float64 time = start + frame;
            UInt64 slot = (UInt64)time % kRingFrames;
            samples[frame] = gRingTimes[slot] == time ? gRingSamples[slot] : 0;
        }
    }
    return noErr;
}

static OSStatus EndIOOperation(AudioServerPlugInDriverRef d, AudioObjectID device, UInt32 client, UInt32 operation,
                               UInt32 frames, const AudioServerPlugInIOCycleInfo* cycle) { return noErr; }

static AudioServerPlugInDriverInterface gInterface = {
    ._reserved = NULL,
    .QueryInterface = QueryInterface,
    .AddRef = AddRef,
    .Release = Release,
    .Initialize = Initialize,
    .CreateDevice = CreateDevice,
    .DestroyDevice = DestroyDevice,
    .AddDeviceClient = AddDeviceClient,
    .RemoveDeviceClient = RemoveDeviceClient,
    .PerformDeviceConfigurationChange = PerformDeviceConfigurationChange,
    .AbortDeviceConfigurationChange = AbortDeviceConfigurationChange,
    .HasProperty = HasProperty,
    .IsPropertySettable = IsPropertySettable,
    .GetPropertyDataSize = GetPropertyDataSize,
    .GetPropertyData = GetPropertyData,
    .SetPropertyData = SetPropertyData,
    .StartIO = StartIO,
    .StopIO = StopIO,
    .GetZeroTimeStamp = GetZeroTimeStamp,
    .WillDoIOOperation = WillDoIOOperation,
    .BeginIOOperation = BeginIOOperation,
    .DoIOOperation = DoIOOperation,
    .EndIOOperation = EndIOOperation,
};
static AudioServerPlugInDriverInterface* gInterfacePointer = &gInterface;
static AudioServerPlugInDriverRef gDriver = &gInterfacePointer;

static HRESULT QueryInterface(void* driver, REFIID uuid, LPVOID* outInterface) {
    if (driver != gDriver || !outInterface) return kAudioHardwareIllegalOperationError;
    CFUUIDRef requested = CFUUIDCreateFromUUIDBytes(NULL, uuid);
    if (!requested) return kAudioHardwareIllegalOperationError;
    Boolean supported = CFEqual(requested, IUnknownUUID) || CFEqual(requested, kAudioServerPlugInDriverInterfaceUUID);
    CFRelease(requested);
    if (!supported) return E_NOINTERFACE;
    atomic_fetch_add(&gRefCount, 1);
    *outInterface = gDriver;
    return S_OK;
}

static ULONG AddRef(void* driver) { return driver == gDriver ? atomic_fetch_add(&gRefCount, 1) + 1 : 0; }

static ULONG Release(void* driver) {
    if (driver != gDriver) return 0;
    unsigned int current = atomic_load(&gRefCount);
    while (current > 0 && !atomic_compare_exchange_weak(&gRefCount, &current, current - 1)) {}
    return current > 0 ? current - 1 : 0;
}

/// The factory named in Info.plist (CFPlugInFactories).
__attribute__((visibility("default")))
void* Cam2MacAudio_Create(CFAllocatorRef allocator, CFUUIDRef requestedType) {
    return CFEqual(requestedType, kAudioServerPlugInTypeUUID) ? gDriver : NULL;
}
