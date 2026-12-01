#import <AppKit/AppKit.h>
#import <AudioToolbox/AudioToolbox.h>
#import <AVFoundation/AVFoundation.h>
#import <ServiceManagement/ServiceManagement.h>
#import <dispatch/dispatch.h>
#include <stdlib.h>

#include "NoiseGenerator.h"

static NSString *const VolumeKey = @"Volume";
static NSString *const PresetKey = @"Preset";
static const NSInteger VolumeStep = 5;

@interface AmbientNoiseApp : NSObject <NSApplicationDelegate, NSMenuDelegate>
@end

@implementation AmbientNoiseApp {
    NSStatusItem *_statusItem;
    NSMenu *_menu;
    NSMenuItem *_previewItem;
    NSMenuItem *_loginItem;
    NSArray<NSMenuItem *> *_presetItems;
    NSSlider *_volumeSlider;
    NSTextField *_volumeLabel;
    NSTrackingArea *_statusTracking;
    id _localScrollMonitor;
    id _hoverScrollMonitor;
    NSTimer *_volumeFeedbackTimer;
    CGFloat _scrollRemainder;

    AVAudioEngine *_engine;
    NoisePreset _preset;
    NSInteger _volume;
}

- (void)applicationDidFinishLaunching:(NSNotification *)notification
{
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    [defaults registerDefaults:@{VolumeKey: @100, PresetKey: @(NoiseSoftRush)}];
    _volume = MAX(0, MIN(100, [defaults integerForKey:VolumeKey]));
    NSInteger savedPreset = [defaults integerForKey:PresetKey];
    _preset = savedPreset >= 0 && savedPreset < NoisePresetCount ? (NoisePreset)savedPreset : NoiseSoftRush;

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

    _previewItem = [_menu addItemWithTitle:@"Play preview" action:@selector(togglePlayback:) keyEquivalent:@""];
    _previewItem.target = self;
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
    _volumeSlider = [NSSlider sliderWithValue:_volume minValue:0 maxValue:100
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
    if (_engine)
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
    if (_engine) {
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
    __block NoiseGenerator generator;
    uint64_t seed;
    arc4random_buf(&seed, sizeof(seed));
    NoiseGeneratorInit(&generator, _preset, seed);

    AVAudioFormat *format = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:NoiseSampleRate channels:2];
    AVAudioSourceNode *source = [[AVAudioSourceNode alloc] initWithFormat:format
        renderBlock:^OSStatus(BOOL *isSilence, const AudioTimeStamp *timestamp, AVAudioFrameCount frames, AudioBufferList *output) {
            if (frames && (output->mNumberBuffers != 2 || !output->mBuffers[0].mData || !output->mBuffers[1].mData))
                return kAudio_ParamError;
            if (frames)
                NoiseGeneratorRender(&generator, output->mBuffers[0].mData, output->mBuffers[1].mData, frames);
            *isSilence = frames == 0;
            return noErr;
        }];

    AVAudioEngine *engine = [[AVAudioEngine alloc] init];
    [engine attachNode:source];
    [engine connect:source to:engine.mainMixerNode format:format];
    engine.mainMixerNode.outputVolume = [self linearVolume];
    NSError *error = nil;
    if (![engine startAndReturnError:&error]) {
        [self showError:@"Ambient Noise could not start playback" error:error];
        return;
    }
    _engine = engine;
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(audioConfigurationChanged:)
                                              name:AVAudioEngineConfigurationChangeNotification object:engine];
    [self updateControls];
}

- (void)stopPlayback
{
    if (!_engine)
        return;
    [NSNotificationCenter.defaultCenter removeObserver:self name:AVAudioEngineConfigurationChangeNotification object:_engine];
    [_engine stop];
    _engine = nil;
    [self updateControls];
}

- (void)audioConfigurationChanged:(NSNotification *)notification
{
    AVAudioEngine *engine = notification.object;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self->_engine != engine || engine.isRunning)
            return;
        NSError *error = nil;
        if (![engine startAndReturnError:&error]) {
            [self stopPlayback];
            [self showError:@"Ambient Noise could not resume playback" error:error];
        }
    });
}

- (void)updateControls
{
    BOOL playing = _engine != nil;
    NSStatusBarButton *button = _statusItem.button;
    NSString *action = playing ? @"Stop" : @"Play";
    NSString *symbol = playing ? @"waveform.circle.fill" : @"waveform";
    NSString *description = [action stringByAppendingString:@" ambient noise"];
    NSImage *icon = [NSImage imageWithSystemSymbolName:symbol accessibilityDescription:description];
    icon.template = YES;
    button.image = icon;
    button.toolTip = [NSString stringWithFormat:@"%@ (%ld%%)\nSecondary click for options", description, (long)_volume];
    [button setAccessibilityHelp:button.toolTip];
    _previewItem.title = playing ? @"Stop preview" : @"Play preview";
    for (NSMenuItem *item in _presetItems)
        item.state = item.tag == _preset ? NSControlStateValueOn : NSControlStateValueOff;

    _volumeSlider.integerValue = _volume;
    _volumeLabel.stringValue = [NSString stringWithFormat:@"%ld%%", (long)_volume];
}

- (void)sliderChanged:(NSSlider *)slider
{
    [self setVolume:slider.integerValue showFeedback:NO];
}

- (void)setVolume:(NSInteger)volume showFeedback:(BOOL)showFeedback
{
    NSInteger clamped = MAX(0, MIN(100, volume));
    if (clamped != _volume) {
        _volume = clamped;
        [NSUserDefaults.standardUserDefaults setInteger:_volume forKey:VolumeKey];
        _engine.mainMixerNode.outputVolume = [self linearVolume];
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
