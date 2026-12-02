#import <AppKit/AppKit.h>
#import <AudioToolbox/AudioToolbox.h>
#import <CoreAudio/CoreAudio.h>
#import <ServiceManagement/ServiceManagement.h>
#import <dispatch/dispatch.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>

#include "NoiseGenerator.h"

static NSString *const VolumeKey = @"Volume";
static NSString *const PresetKey = @"Preset";
static NSString *const AmplifyKey = @"AllowVolumeAbove100";
static const NSInteger VolumeStep = 5;
// With the cubic volume curve, 150% is +10.6 dB. Soft rush clips on about 3 of 88,200 samples per second there.
static const NSInteger AmplifiedMaxVolume = 150;
// About 85 ms at 48 kHz. Fewer IO cycles cost less CPU, and the HAL applies the size to this process only.
static const UInt32 IOBufferFrames = 4096;
static const AudioObjectPropertyAddress DefaultOutputAddress = {
    kAudioHardwarePropertyDefaultOutputDevice, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain};

typedef struct {
    NoiseGenerator generator;
    _Atomic float targetGain;
    float gain;
} Playback;

static OSStatus RenderNoise(void *context, AudioUnitRenderActionFlags *flags, const AudioTimeStamp *timestamp,
                            UInt32 bus, UInt32 frames, AudioBufferList *output)
{
    if (!frames)
        return noErr;
    size_t bytes = (size_t)frames * sizeof(float);
    if (!output || output->mNumberBuffers != 2 || !output->mBuffers[0].mData || !output->mBuffers[1].mData ||
        output->mBuffers[0].mDataByteSize < bytes || output->mBuffers[1].mDataByteSize < bytes)
        return kAudio_ParamError;
    Playback *playback = context;
    float *left = output->mBuffers[0].mData;
    float *right = output->mBuffers[1].mData;
    float gain = playback->gain;
    float target = atomic_load_explicit(&playback->targetGain, memory_order_relaxed);
    if (gain == 0 && target == 0) {
        memset(left, 0, bytes);
        memset(right, 0, bytes);
        if (flags)
            *flags |= kAudioUnitRenderAction_OutputIsSilence;
        return noErr;
    }

    NoiseGeneratorRender(&playback->generator, left, right, frames);
    if (flags)
        *flags &= ~kAudioUnitRenderAction_OutputIsSilence;
    if (gain == target) {
        if (gain != 1) {
            for (UInt32 i = 0; i < frames; ++i) {
                left[i] *= gain;
                right[i] *= gain;
            }
        }
        return noErr;
    }

    // Ramp to the latest volume across the buffer so that volume changes don't step.
    float step = (target - gain) / frames;
    for (UInt32 i = 0; i < frames; ++i) {
        gain += step;
        left[i] *= gain;
        right[i] *= gain;
    }
    playback->gain = target;
    return noErr;
}

static void RequestLargeIOBuffer(AudioUnit unit)
{
    AudioDeviceID device = kAudioObjectUnknown;
    UInt32 size = sizeof(device);
    if (AudioUnitGetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &device, &size))
        return;
    AudioObjectPropertyAddress address = {
        kAudioDevicePropertyBufferFrameSizeRange, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain};
    AudioValueRange range;
    size = sizeof(range);
    if (AudioObjectGetPropertyData(device, &address, 0, NULL, &size, &range))
        return;
    // Playback still works at the device's default size if this fails.
    UInt32 frames = (UInt32)MAX(range.mMinimum, MIN((Float64)IOBufferFrames, range.mMaximum));
    AudioUnitSetProperty(unit, kAudioDevicePropertyBufferFrameSize, kAudioUnitScope_Global, 0, &frames, sizeof(frames));
}

@interface AmbientNoiseApp : NSObject <NSApplicationDelegate, NSMenuDelegate>
@end

static NSImage *LoadStatusIcon(NSString *name, NSString *description, NSString *fallbackSymbol)
{
    NSURL *url = [NSBundle.mainBundle URLForResource:name withExtension:@"pdf"];
    NSImage *image = url ? [[NSImage alloc] initWithContentsOfURL:url] : nil;
    if (!image)
        image = [NSImage imageWithSystemSymbolName:fallbackSymbol accessibilityDescription:description];
    image.size = NSMakeSize(18, 18);
    image.template = YES;
    image.accessibilityDescription = description;
    return image;
}

@implementation AmbientNoiseApp {
    NSStatusItem *_statusItem;
    NSImage *_idleIcon;
    NSImage *_playingIcon;
    NSMenu *_menu;
    NSMenuItem *_amplifyItem;
    NSMenuItem *_loginItem;
    NSArray<NSMenuItem *> *_presetItems;
    NSSlider *_volumeSlider;
    NSTextField *_volumeLabel;
    NSTrackingArea *_statusTracking;
    id _localScrollMonitor;
    id _hoverScrollMonitor;
    NSTimer *_volumeFeedbackTimer;
    CGFloat _scrollRemainder;

    AudioUnit _output;
    Playback *_playback;
    AudioObjectPropertyListenerBlock _defaultOutputListener;
    uint64_t _outputGeneration;
    NoisePreset _preset;
    NSInteger _volume;
    BOOL _allowAmplification;
}

- (void)applicationDidFinishLaunching:(NSNotification *)notification
{
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    [defaults registerDefaults:@{VolumeKey: @100, PresetKey: @(NoiseSoftRush), AmplifyKey: @NO}];
    _allowAmplification = [defaults boolForKey:AmplifyKey];
    _volume = MAX(0, MIN([self maxVolume], [defaults integerForKey:VolumeKey]));
    NSInteger savedPreset = [defaults integerForKey:PresetKey];
    _preset = savedPreset >= 0 && savedPreset < NoisePresetCount ? (NoisePreset)savedPreset : NoiseSoftRush;

    _idleIcon = LoadStatusIcon(@"waveform-symbolic", @"Play ambient noise", @"waveform");
    _playingIcon = LoadStatusIcon(@"waveform-active-symbolic", @"Stop ambient noise", @"waveform.circle.fill");
    _statusItem = [NSStatusBar.systemStatusBar statusItemWithLength:NSVariableStatusItemLength];
    NSStatusBarButton *button = _statusItem.button;
    button.target = self;
    button.action = @selector(statusClicked:);
    button.imagePosition = NSImageLeft;
    [button sendActionOn:NSEventMaskLeftMouseUp | NSEventMaskRightMouseUp];
    [button setAccessibilityLabel:@"Ambient Noise"];

    [self buildMenu];
    [self updateControls];
    [self installScrollHandling];

    if (SMAppService.mainAppService.status == SMAppServiceStatusEnabled)
        [self startPlayback];
}

- (void)buildMenu
{
    _menu = [[NSMenu alloc] initWithTitle:@"Ambient Noise"];
    _menu.autoenablesItems = NO;
    _menu.delegate = self;

    NSMenuItem *presets = [_menu addItemWithTitle:@"Noise type" action:NULL keyEquivalent:@""];
    presets.submenu = [[NSMenu alloc] initWithTitle:@"Noise type"];
    presets.submenu.autoenablesItems = NO;
    NSArray<NSString *> *names = @[@"Soft rush", @"Brown / red", @"Pink", @"White", @"Gaussian white", @"Blue", @"Violet"];
    NSMutableArray<NSMenuItem *> *items = [NSMutableArray arrayWithCapacity:names.count];
    for (NSInteger preset = 0; preset < (NSInteger)names.count; ++preset) {
        NSMenuItem *item = [presets.submenu addItemWithTitle:names[preset]
                                                    action:@selector(selectPreset:) keyEquivalent:@""];
        item.target = self;
        item.tag = preset;
        [items addObject:item];
    }
    _presetItems = [items copy];

    NSMenuItem *level = [_menu addItemWithTitle:@"Volume" action:NULL keyEquivalent:@""];
    NSView *row = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 240, 36)];
    _volumeSlider = [NSSlider sliderWithValue:_volume minValue:0 maxValue:[self maxVolume]
                                      target:self action:@selector(sliderChanged:)];
    _volumeSlider.continuous = YES;
    _volumeSlider.frame = NSMakeRect(14, 8, 159, 20);
    [_volumeSlider setAccessibilityLabel:@"Noise volume"];
    _volumeLabel = [NSTextField labelWithString:@""];
    _volumeLabel.alignment = NSTextAlignmentRight;
    _volumeLabel.font = [NSFont monospacedDigitSystemFontOfSize:NSFont.systemFontSize weight:NSFontWeightRegular];
    _volumeLabel.frame = NSMakeRect(177, 9, 48, 18);
    [row addSubview:_volumeSlider];
    [row addSubview:_volumeLabel];
    level.view = row;
    _amplifyItem = [_menu addItemWithTitle:@"Allow volume above 100%" action:@selector(toggleAmplification:)
                             keyEquivalent:@""];
    _amplifyItem.target = self;

    [_menu addItem:NSMenuItem.separatorItem];
    _loginItem = [_menu addItemWithTitle:@"Play at login" action:@selector(toggleLogin:) keyEquivalent:@""];
    _loginItem.target = self;
    [_menu addItem:NSMenuItem.separatorItem];
    [_menu addItemWithTitle:@"Quit Ambient Noise" action:@selector(terminate:) keyEquivalent:@"q"].target = NSApp;
}

- (void)menuWillOpen:(NSMenu *)menu
{
    SMAppServiceStatus status = SMAppService.mainAppService.status;
    _loginItem.state = status == SMAppServiceStatusEnabled ? NSControlStateValueOn :
        (status == SMAppServiceStatusRequiresApproval ? NSControlStateValueMixed : NSControlStateValueOff);
}

- (void)statusClicked:(id)sender
{
    NSEvent *event = NSApp.currentEvent;
    if (event.type == NSEventTypeRightMouseUp || (event.modifierFlags & NSEventModifierFlagControl)) {
        NSStatusBarButton *button = _statusItem.button;
        [_menu popUpMenuPositioningItem:nil atLocation:NSMakePoint(0, 0) inView:button];
        return;
    }
    [self togglePlayback:sender];
}

- (void)togglePlayback:(id)sender
{
    if (_output)
        [self stopPlayback];
    else
        [self startPlayback];
}

- (void)selectPreset:(NSMenuItem *)item
{
    NoisePreset preset = (NoisePreset)item.tag;
    if (preset == _preset)
        return;

    _preset = preset;
    [NSUserDefaults.standardUserDefaults setInteger:_preset forKey:PresetKey];
    if (_output) {
        [self stopPlayback];
        [self startPlayback];
    } else {
        [self updateControls];
    }
}

- (float)linearVolume
{
    float volume = (float)_volume / 100.0f;
    return volume * volume * volume;
}

- (void)startPlayback
{
    NSError *error = nil;
    if (![self startOutput:&error])
        [self showError:@"Ambient Noise could not start playback" error:error];
}

- (BOOL)startOutput:(NSError **)error
{
    AudioComponentDescription description = {
        .componentType = kAudioUnitType_Output,
        .componentSubType = kAudioUnitSubType_DefaultOutput,
        .componentManufacturer = kAudioUnitManufacturer_Apple,
    };
    AudioComponent component = AudioComponentFindNext(NULL, &description);
    AudioUnit unit = NULL;
    Playback *playback = calloc(1, sizeof(*playback));
    OSStatus status = playback ? kAudio_UnimplementedError : kAudio_MemFullError;
    if (playback && component)
        status = AudioComponentInstanceNew(component, &unit);
    if (!status) {
        uint64_t seed;
        arc4random_buf(&seed, sizeof(seed));
        NoiseGeneratorInit(&playback->generator, _preset, seed);
        playback->gain = [self linearVolume];
        atomic_init(&playback->targetGain, playback->gain);

        AudioStreamBasicDescription format = {
            .mSampleRate = NoiseSampleRate,
            .mFormatID = kAudioFormatLinearPCM,
            .mFormatFlags = kAudioFormatFlagsNativeFloatPacked | kAudioFormatFlagIsNonInterleaved,
            .mBytesPerPacket = sizeof(float),
            .mFramesPerPacket = 1,
            .mBytesPerFrame = sizeof(float),
            .mChannelsPerFrame = 2,
            .mBitsPerChannel = 32,
        };
        AURenderCallbackStruct callback = {RenderNoise, playback};
        // Leave room for the resampler when the device runs below 44.1 kHz.
        UInt32 maxFrames = 2 * IOBufferFrames;
        status = AudioUnitSetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0,
                                      &format, sizeof(format));
        if (!status)
            status = AudioUnitSetProperty(unit, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0,
                                          &callback, sizeof(callback));
        if (!status) {
            // Buffer tuning is optional for an output unit.
            AudioUnitSetProperty(unit, kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, 0,
                                 &maxFrames, sizeof(maxFrames));
            RequestLargeIOBuffer(unit);
            status = AudioUnitInitialize(unit);
        }
        if (!status)
            status = AudioOutputUnitStart(unit);
    }
    if (status) {
        if (unit)
            AudioComponentInstanceDispose(unit);
        free(playback);
        *error = [NSError errorWithDomain:NSOSStatusErrorDomain code:status userInfo:nil];
        return NO;
    }

    _output = unit;
    _playback = playback;
    uint64_t generation = ++_outputGeneration;
    __weak AmbientNoiseApp *weakSelf = self;
    AudioObjectPropertyListenerBlock listener = ^(UInt32 count, const AudioObjectPropertyAddress *addresses) {
        AmbientNoiseApp *app = weakSelf;
        // A notification from the previous output may still be queued.
        if (app && app->_outputGeneration == generation)
            [app defaultOutputChanged];
    };
    if (AudioObjectAddPropertyListenerBlock(kAudioObjectSystemObject, &DefaultOutputAddress,
                                            dispatch_get_main_queue(), listener) == noErr)
        _defaultOutputListener = listener;
    [self updateControls];
    return YES;
}

- (void)stopPlayback
{
    if (!_output)
        return;
    ++_outputGeneration;
    if (_defaultOutputListener) {
        AudioObjectRemovePropertyListenerBlock(kAudioObjectSystemObject, &DefaultOutputAddress,
                                               dispatch_get_main_queue(), _defaultOutputListener);
        _defaultOutputListener = nil;
    }
    AudioOutputUnitStop(_output);
    AudioComponentInstanceDispose(_output);
    _output = NULL;
    free(_playback);
    _playback = NULL;
    [self updateControls];
}

- (void)defaultOutputChanged
{
    if (!_output)
        return;
    // Start again on the new device so that it also gets the larger IO buffer.
    [self stopPlayback];
    NSError *error = nil;
    if (![self startOutput:&error])
        [self showError:@"Ambient Noise could not resume playback" error:error];
}

- (void)updateControls
{
    BOOL playing = _output != NULL;
    NSStatusBarButton *button = _statusItem.button;
    NSString *action = playing ? @"Stop" : @"Play";
    NSString *description = [action stringByAppendingString:@" ambient noise"];
    button.image = playing ? _playingIcon : _idleIcon;
    button.toolTip = [NSString stringWithFormat:@"%@ (%ld%%)\nSecondary click for options", description, (long)_volume];
    [button setAccessibilityHelp:button.toolTip];
    for (NSMenuItem *item in _presetItems)
        item.state = item.tag == _preset ? NSControlStateValueOn : NSControlStateValueOff;

    _amplifyItem.state = _allowAmplification ? NSControlStateValueOn : NSControlStateValueOff;
    _volumeSlider.maxValue = [self maxVolume];
    _volumeSlider.integerValue = _volume;
    _volumeLabel.stringValue = [NSString stringWithFormat:@"%ld%%", (long)_volume];
}

- (void)sliderChanged:(NSSlider *)slider
{
    [self setVolume:slider.integerValue showFeedback:NO];
}

- (NSInteger)maxVolume
{
    return _allowAmplification ? AmplifiedMaxVolume : 100;
}

- (void)toggleAmplification:(id)sender
{
    _allowAmplification = !_allowAmplification;
    [NSUserDefaults.standardUserDefaults setBool:_allowAmplification forKey:AmplifyKey];
    if (_volume > [self maxVolume])
        [self setVolume:[self maxVolume] showFeedback:NO];
    [self updateControls];
}

- (void)setVolume:(NSInteger)volume showFeedback:(BOOL)showFeedback
{
    NSInteger clamped = MAX(0, MIN([self maxVolume], volume));
    if (clamped != _volume) {
        _volume = clamped;
        [NSUserDefaults.standardUserDefaults setInteger:_volume forKey:VolumeKey];
        if (_playback)
            atomic_store_explicit(&_playback->targetGain, [self linearVolume], memory_order_relaxed);
        [self updateControls];
    }
    if (!showFeedback)
        return;

    _statusItem.button.title = [NSString stringWithFormat:@" %ld%%", (long)_volume];
    [_volumeFeedbackTimer invalidate];
    __weak AmbientNoiseApp *weakSelf = self;
    _volumeFeedbackTimer = [NSTimer scheduledTimerWithTimeInterval:1.2 repeats:NO block:^(NSTimer *timer) {
        AmbientNoiseApp *app = weakSelf;
        if (app) {
            app->_statusItem.button.title = @"";
            app->_volumeFeedbackTimer = nil;
        }
    }];
}

- (BOOL)pointerIsOverStatusItem
{
    NSStatusBarButton *button = _statusItem.button;
    NSWindow *window = button.window;
    if (!window.isVisible)
        return NO;
    NSRect rect = [window convertRectToScreen:[button convertRect:button.bounds toView:nil]];
    return NSPointInRect(NSEvent.mouseLocation, rect);
}

- (BOOL)handleScroll:(NSEvent *)event
{
    if (![self pointerIsOverStatusItem])
        return NO;
    CGFloat vertical = event.scrollingDeltaY;
    if (vertical == 0 || event.momentumPhase != NSEventPhaseNone)
        return YES;

    NSInteger steps;
    if (event.hasPreciseScrollingDeltas) {
        if (event.phase == NSEventPhaseBegan)
            _scrollRemainder = 0;
        _scrollRemainder += vertical;
        steps = (NSInteger)(_scrollRemainder / 12.0);
        _scrollRemainder -= steps * 12.0;
    } else {
        steps = vertical > 0 ? 1 : -1;
    }
    if (steps)
        [self setVolume:_volume + steps * VolumeStep showFeedback:YES];
    return YES;
}

- (void)installScrollHandling
{
    _statusTracking = [[NSTrackingArea alloc] initWithRect:NSZeroRect
        options:NSTrackingMouseEnteredAndExited | NSTrackingActiveAlways | NSTrackingInVisibleRect
        owner:self userInfo:nil];
    [_statusItem.button addTrackingArea:_statusTracking];

    __weak AmbientNoiseApp *weakSelf = self;
    _localScrollMonitor = [NSEvent addLocalMonitorForEventsMatchingMask:NSEventMaskScrollWheel
        handler:^NSEvent *(NSEvent *event) {
            return [weakSelf handleScroll:event] ? nil : event;
        }];
}

- (void)mouseEntered:(NSEvent *)event
{
    if (_hoverScrollMonitor)
        return;
    // Status-item scrolls can be routed to another app when it has focus.
    __weak AmbientNoiseApp *weakSelf = self;
    _hoverScrollMonitor = [NSEvent addGlobalMonitorForEventsMatchingMask:NSEventMaskScrollWheel
        handler:^(NSEvent *scroll) { [weakSelf handleScroll:scroll]; }];
}

- (void)mouseExited:(NSEvent *)event
{
    if (_hoverScrollMonitor) {
        [NSEvent removeMonitor:_hoverScrollMonitor];
        _hoverScrollMonitor = nil;
    }
    _scrollRemainder = 0;
}

- (void)toggleLogin:(id)sender
{
    SMAppService *service = SMAppService.mainAppService;
    NSError *error = nil;
    if (service.status == SMAppServiceStatusEnabled || service.status == SMAppServiceStatusRequiresApproval) {
        if (![service unregisterAndReturnError:&error])
            [self showError:@"Could not turn off playback at login" error:error];
    } else if (![service registerAndReturnError:&error]) {
        [self showError:@"Could not turn on playback at login" error:error];
    } else if (service.status == SMAppServiceStatusRequiresApproval) {
        [SMAppService openSystemSettingsLoginItems];
    }
}

- (void)showError:(NSString *)message error:(NSError *)error
{
    NSAlert *alert = [[NSAlert alloc] init];
    alert.alertStyle = NSAlertStyleWarning;
    alert.messageText = message;
    alert.informativeText = error.localizedDescription ?: @"Try again.";
    [NSApp activateIgnoringOtherApps:YES];
    [alert runModal];
}

- (void)applicationWillTerminate:(NSNotification *)notification
{
    [self stopPlayback];
    [_volumeFeedbackTimer invalidate];
    [self mouseExited:nil];
    if (_localScrollMonitor)
        [NSEvent removeMonitor:_localScrollMonitor];
    [_statusItem.button removeTrackingArea:_statusTracking];
}

@end

int main(void)
{
    @autoreleasepool {
        NSApplication *app = NSApplication.sharedApplication;
        __attribute__((objc_precise_lifetime)) AmbientNoiseApp *delegate = [[AmbientNoiseApp alloc] init];
        app.delegate = delegate;
        [app run];
    }
    return 0;
}
