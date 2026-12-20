/* SPDX-License-Identifier: GPL-2.0-only */
#import <Cocoa/Cocoa.h>
#import <QuartzCore/QuartzCore.h>
#import <CoreImage/CoreImage.h>
#import <CoreVideo/CoreVideo.h>
#import <AVFoundation/AVFoundation.h>
#import <AudioToolbox/AudioToolbox.h>
#include <pthread.h>
#include "capture.h"
#include "shared.h"
#include "processing.h"
#include "display-aspect.h"
#include "status-frame.h"
#import <Sparkle/Sparkle.h>
#import "PluginInstaller.h"

#define AUDIO_CAPACITY 192000
#define OVERLAY_IDLE 2.5
#define SETTINGS_WIDTH 518
#define SETTINGS_INSET 24
#define SETTINGS_RAIL 162

/* The palette from the Figma file. Red and green only ever report state. */
enum { HD_BG=0x0E0F11,HD_PLATE=0x191B1E,HD_PLATE_UP=0x22252A,HD_LINE=0x33373D,HD_TEXT=0xF4F5F6,HD_MUTE=0xAEB3BA,HD_AMBER=0xF2A93B,HD_RED=0xE5484D,HD_REC=0xC7363B,HD_GREEN=0x46C26B };
static NSColor *hex(unsigned v) { return [NSColor colorWithSRGBRed:(v>>16&255)/255. green:(v>>8&255)/255. blue:(v&255)/255. alpha:1]; }

/* A rack meter: separate lamps read as a level at a glance, where a smooth bar
 * needs its end hunted for over a moving picture. */
#define METER_LAMPS 20
@interface HDMeter : NSView
@property (nonatomic) double doubleValue;
@end
@implementation HDMeter
- (void)setDoubleValue:(double)value {
 if(value==_doubleValue) return;
 _doubleValue=value;self.needsDisplay=YES;self.accessibilityValue=@(value);
}
- (NSAccessibilityRole)accessibilityRole { return NSAccessibilityLevelIndicatorRole; }
- (BOOL)isAccessibilityElement { return YES; }
- (NSSize)intrinsicContentSize { return NSMakeSize(METER_LAMPS*6-2,14); }
- (void)drawRect:(NSRect)dirty {
 (void)dirty;
 int lit=(int)ceil(fmin(fmax(self.doubleValue,0),1)*METER_LAMPS);
 for(int i=0;i<METER_LAMPS;i++) {
  [(i>=lit?hex(HD_PLATE_UP):i>=18?hex(HD_RED):i>=15?hex(HD_AMBER):hex(HD_MUTE)) setFill];
  [[NSBezierPath bezierPathWithRoundedRect:NSMakeRect(i*6,0,4,14) xRadius:1 yRadius:1] fill];
 }
}
@end

@interface CaptureApp : NSObject <NSApplicationDelegate,NSWindowDelegate,SPUUpdaterDelegate> {
@public
 atomic_bool stop,framePending,monitor,muted,limiterOn,recording;
 atomic_int gainCentiBel; // dB × 100, read on the capture thread.
 _Atomic float meterPeak;
 atomic_uint_fast64_t session;
 pthread_t worker; BOOL workerStarted;
 pthread_mutex_t audioLock;
 uint8_t audioRing[AUDIO_CAPACITY]; size_t audioRead,audioWrite,audioCount;
 AudioQueueRef audioQueue; unsigned audioRate;
 hd_audio_state audioState;
 // Writer state is touched by the capture thread and the main thread; writerLock covers all of it.
 pthread_mutex_t writerLock;
 CMAudioFormatDescriptionRef recordAudioFormat;
 uint64_t recordEpoch; BOOL recordSessionStarted;
 hd_mode recordMode,liveMode; BOOL haveLiveMode;
 unsigned sourceScan; // Capture worker only; snapshot with each frame for UI.
}
- (void)setBadge:(NSString *)text tint:(NSColor *)tint;
- (void)setRecordAvailable:(BOOL)available;
- (void)layoutPicture;
@property NSWindow *window;
@property NSView *preview;
@property CALayer *picture;
@property NSImageView *placeholder;
@property NSString *statusKey;
@property NSString *shownTitle,*shownDetail;
@property hd_status shownStatus;
@property NSView *topStrip;
@property NSLayoutConstraint *previewTop,*stripHeightConstraint;
@property CGFloat stripHeight;
@property NSView *badgeRow;
@property NSView *recordGroup;
@property NSTextField *badge;
@property NSView *badgeDot;
@property NSTextField *mode;
@property NSView *overlay;
@property NSButton *audioButton;
@property NSButton *pauseButton;
@property NSButton *recordButton;
@property NSTextField *elapsed;
@property NSButton *fullScreenButton;
@property AVAssetWriter *writer;
@property AVAssetWriterInput *videoInput,*audioInput;
@property AVAssetWriterInputPixelBufferAdaptor *adaptor;
@property NSURL *recordingURL;
@property NSDate *recordingStart;
@property HDMeter *meter,*settingsMeter;
@property NSTextField *sizeChip,*rateChip,*audioChip;
@property NSStackView *chips;
@property NSWindow *settingsWindow,*aboutWindow;
@property NSArray<NSView *> *settingsPanes;
@property NSArray<NSButton *> *settingsTabs;
@property NSTextField *peakReadout;
@property NSTextField *recordingFolderLabel;
@property NSTextField *cardValue,*linkValue,*signalValue;
@property NSView *slowLinkBanner;
// The mode line has one owner: a note outranks the live or status text until it expires.
@property NSString *statusHint,*note;
@property SPUStandardUpdaterController *updater;
@property NSString *launchVersion;
@property NSView *updateBar;
@property NSTextField *updateLabel;
@property unsigned updateTicks;
@property NSDate *noteUntil;
@property BOOL noteIsError;
@property NSSlider *gainSlider;
@property NSTextField *gainReadout;
@property CIContext *imageContext;
@property BOOL paused;
@property (readonly) BOOL overlayPinned;
@property BOOL closing;
@property float meterLevel;
@property NSDate *lastFrame;
@property NSDate *lastPointer;
@property NSTimer *watchdog;
@property NSTimer *meterTimer;
- (void)displayStatus:(hd_status)status detail:(NSString *)detail;
- (void)startCapture;
- (void)stopCapture;
- (void)pushAudio:(const uint8_t *)data bytes:(size_t)bytes rate:(unsigned)rate timestamp:(uint64_t)timestamp;
- (void)recordVideo:(CVPixelBufferRef)pixel timestamp:(uint64_t)timestamp mode:(const hd_mode *)mode;
- (void)recordAudio:(const uint8_t *)pcm bytes:(size_t)bytes rate:(unsigned)rate timestamp:(uint64_t)timestamp;
- (void)stopRecording:(NSString *)reason completion:(void (^)(void))done;
@end

static NSTextField *label(NSString *text,CGFloat size,NSFontWeight weight,NSColor *color) {
 NSTextField *v=[NSTextField labelWithString:text]; v.font=[NSFont systemFontOfSize:size weight:weight];v.textColor=color;v.lineBreakMode=NSLineBreakByWordWrapping;return v;
}
/* The header's line about the card. Revision 4 is what this was built and
 * tested on; the older ones are tried, and say so. */
static NSString *cardLine(void) {
 int speed=-1,product=hd_device_find(&speed);
 /* The link is whatever the cable, hub and port negotiated, not what the card
  * can do: a USB 2.0 path says so here instead of claiming USB 3. */
 NSString *link=speed<0?@"USB":speed<HD_SPEED_SUPER?@"USB 2.0":@"USB 3";
 if(product==0) return @"No card on USB";
 return product>0 && product!=0x76?[NSString stringWithFormat:@"Older revision %04x · %@, untested",product,link]:[NSString stringWithFormat:@"Rev 4 · %@",link];
}
/* Below SuperSpeed the card enumerates and then starves, so say which part of
 * the chain is wrong rather than connecting forever. nil when the link is fine. */
static NSString *slowLinkDetail(void) { return hd_slow_link()?@HD_SLOW_LINK_DETAIL:nil; }
/* One fact in the state bar. Hairlines between facts rather than a box around
 * each, because the bar is already the container. */
static NSTextField *fact(void) {
 NSTextField *value=label(@"",12,NSFontWeightMedium,NSColor.whiteColor);
 value.font=[NSFont monospacedDigitSystemFontOfSize:12 weight:NSFontWeightMedium];value.lineBreakMode=NSLineBreakByClipping;
 return value;
}
static NSView *hairline(void) {
 NSView *line=[[NSView alloc] init];line.wantsLayer=YES;line.layer.backgroundColor=[NSColor colorWithWhite:1 alpha:.2].CGColor;
 [line.widthAnchor constraintEqualToConstant:1].active=YES;[line.heightAnchor constraintEqualToConstant:14].active=YES;
 return line;
}
/* The control module is a solid plate: its controls have to read the same over
 * any frame of video, which glass cannot promise. */
static NSView *plate(NSView *content,CGFloat radius) {
 NSView *bar=[[NSView alloc] init];
 bar.wantsLayer=YES;bar.layer.backgroundColor=hex(HD_PLATE).CGColor;bar.layer.cornerRadius=radius;
 bar.layer.borderColor=hex(HD_LINE).CGColor;bar.layer.borderWidth=1;
 content.translatesAutoresizingMaskIntoConstraints=NO;[bar addSubview:content];
 [NSLayoutConstraint activateConstraints:@[[content.leadingAnchor constraintEqualToAnchor:bar.leadingAnchor],[content.trailingAnchor constraintEqualToAnchor:bar.trailingAnchor],[content.topAnchor constraintEqualToAnchor:bar.topAnchor],[content.bottomAnchor constraintEqualToAnchor:bar.bottomAnchor]]];
 return bar;
}
/* The mark without its tile, for sitting directly on the top strip. */
static NSImage *markImage(CGFloat size) {
 return [NSImage imageWithSize:NSMakeSize(size,size) flipped:YES drawingHandler:^BOOL(NSRect rect) {
  (void)rect;CGFloat k=size/1024;
  NSBezierPath *trace=[NSBezierPath bezierPath];
  trace.lineWidth=88*k;trace.lineCapStyle=NSLineCapStyleRound;trace.lineJoinStyle=NSLineJoinStyleRound;
  [trace moveToPoint:NSMakePoint(566*k,350*k)];[trace lineToPoint:NSMakePoint(431*k,350*k)];
  [trace appendBezierPathWithArcWithCenter:NSMakePoint(431*k,431*k) radius:81*k startAngle:-90 endAngle:90 clockwise:YES];
  [trace lineToPoint:NSMakePoint(593*k,512*k)];
  [trace appendBezierPathWithArcWithCenter:NSMakePoint(593*k,593*k) radius:81*k startAngle:-90 endAngle:90 clockwise:NO];
  [trace lineToPoint:NSMakePoint(350*k,674*k)];
  [hex(HD_TEXT) setStroke];[trace stroke];
  [hex(HD_AMBER) setFill];[[NSBezierPath bezierPathWithOvalInRect:NSMakeRect(646*k,306*k,88*k,88*k)] fill];
  return YES;
 }];
}
static NSButton *iconButton(NSString *symbol,NSString *tip,id target,SEL action) {
 NSButton *b=[NSButton buttonWithImage:[NSImage imageWithSystemSymbolName:symbol accessibilityDescription:tip]?:[NSImage new] target:target action:action];
 b.bezelStyle=NSBezelStyleRegularSquare;b.bordered=NO;b.imageScaling=NSImageScaleProportionallyDown;b.contentTintColor=hex(HD_TEXT);b.toolTip=tip;
 b.symbolConfiguration=[NSImageSymbolConfiguration configurationWithPointSize:15 weight:NSFontWeightMedium];
 [b.widthAnchor constraintEqualToConstant:34].active=YES;[b.heightAnchor constraintEqualToConstant:34].active=YES;
 return b;
}
static void setSymbol(NSButton *button,NSString *symbol,NSString *tip) {
 NSImage *image=[NSImage imageWithSystemSymbolName:symbol accessibilityDescription:tip];
 if(image)button.image=image;
 button.toolTip=tip;
}
/* Escape closes a settings window only if something in it answers for Escape. */
@interface HDSettingsWindow : NSWindow
@end
@implementation HDSettingsWindow
- (void)cancelOperation:(id)sender { (void)sender;[self performClose:nil]; }
@end

static void audioFill(void *ctx,AudioQueueRef queue,AudioQueueBufferRef buffer) {
 CaptureApp *app=(__bridge CaptureApp *)ctx;
 pthread_mutex_lock(&app->audioLock);
 size_t bytes=buffer->mAudioDataBytesCapacity;
 uint8_t *dst=buffer->mAudioData;
 for(size_t i=0;i<bytes;i++) {
  if(app->audioCount) { dst[i]=app->audioRing[app->audioRead];app->audioRead=(app->audioRead+1)%AUDIO_CAPACITY;app->audioCount--; }
  else dst[i]=0;
 }
 pthread_mutex_unlock(&app->audioLock);
 buffer->mAudioDataByteSize=(UInt32)bytes;AudioQueueEnqueueBuffer(queue,buffer,0,NULL);
}
static void captureMessage(void *ctx,const char *message) { (void)ctx;fprintf(stderr,"[HD60 S] %s\n",message); }
static void captureStatus(void *ctx,hd_status status,const char *detail) {
 CaptureApp *app=(__bridge CaptureApp *)ctx;NSString *text=[NSString stringWithUTF8String:detail];uint64_t generation=atomic_load(&app->session);
 dispatch_async(dispatch_get_main_queue(),^{ if(!app.closing && generation==atomic_load(&app->session)) [app displayStatus:status detail:text]; });
}
static void captureVideo(void *ctx,const uint8_t *bytes,const hd_mode *mode,uint64_t timestamp) {
 CaptureApp *app=(__bridge CaptureApp *)ctx;
 bool rec=atomic_load(&app->recording);
 // Display is throttled to one in-flight frame; recording must still see every frame.
 bool display=!atomic_exchange(&app->framePending,true);
 if(!rec && !display) return;
 @autoreleasepool {
  CVPixelBufferRef pixel=NULL;
  NSDictionary *attrs=@{(id)kCVPixelBufferIOSurfacePropertiesKey:@{}};
  CVReturn result=CVPixelBufferCreate(NULL,mode->width,mode->height,kCVPixelFormatType_422YpCbCr8_yuvs,(__bridge CFDictionaryRef)attrs,&pixel);
  if(result) { if(display)atomic_store(&app->framePending,false);return; }
  CVPixelBufferLockBaseAddress(pixel,0);
  uint8_t *dst=CVPixelBufferGetBaseAddress(pixel);size_t stride=CVPixelBufferGetBytesPerRow(pixel);
  for(unsigned row=0;row<mode->height;row++) memcpy(dst+row*stride,bytes+(size_t)row*mode->width*2,mode->width*2);
  CVPixelBufferUnlockBaseAddress(pixel,0);
  CVBufferSetAttachment(pixel,kCVImageBufferYCbCrMatrixKey,mode->bt709?kCVImageBufferYCbCrMatrix_ITU_R_709_2:kCVImageBufferYCbCrMatrix_ITU_R_601_4,kCVAttachmentMode_ShouldPropagate);
  if(rec) [app recordVideo:pixel timestamp:timestamp mode:mode];
  if(!display) { CVPixelBufferRelease(pixel);return; }
  CIImage *image=[CIImage imageWithCVPixelBuffer:pixel];
  CGImageRef rendered=[app.imageContext createCGImage:image fromRect:CGRectMake(0,0,mode->width,mode->height)];
  CVPixelBufferRelease(pixel);
  if(!rendered) { atomic_store(&app->framePending,false);return; }
  NSString *scan=app->sourceScan==2?@"i":app->sourceScan==1?@"p":@"";
  NSString *size=[NSString stringWithFormat:@"%u × %u%@",mode->width,mode->height,scan];
  NSString *rate=[NSString stringWithFormat:@"%.2f %@",mode->rate/(mode->fractional?1.001:1),app->sourceScan==2?@"fields/s":@"fps"];
  NSString *sound=mode->audio_rate?[NSString stringWithFormat:@"%u kHz",mode->audio_rate/1000]:@"No audio";
  hd_mode current=*mode;
  uint64_t generation=atomic_load(&app->session);
  dispatch_async(dispatch_get_main_queue(),^{
   if(!app.closing && generation==atomic_load(&app->session) && !atomic_load(&app->stop)) {
    app->liveMode=current;app->haveLiveMode=YES;
    [app layoutPicture];
    app.picture.contents=(__bridge id)rendered;app.placeholder.hidden=YES;app.statusKey=nil;
    if(!atomic_load(&app->recording)) [app setBadge:@"Live" tint:hex(HD_GREEN)];[app setRecordAvailable:YES];
    app.sizeChip.stringValue=size;app.rateChip.stringValue=rate;app.audioChip.stringValue=sound;app.chips.hidden=NO;
    app.statusHint=cardLine();app.lastFrame=[NSDate date];
   }
   CGImageRelease(rendered);atomic_store(&app->framePending,false);
  });
 }
}
static void captureScan(void *ctx,unsigned scan) { ((__bridge CaptureApp *)ctx)->sourceScan=scan; }
static void captureAudio(void *ctx,const uint8_t *data,size_t bytes,unsigned rate,uint64_t timestamp) {
 [(__bridge CaptureApp *)ctx pushAudio:data bytes:bytes rate:rate timestamp:timestamp];
}
static void *captureWorker(void *ctx) {
 CaptureApp *app=(__bridge CaptureApp *)ctx;
 @autoreleasepool {
  hd_callbacks callbacks={.video=captureVideo,.audio=captureAudio,.message=captureMessage,.context=ctx,.status=captureStatus,.scan=captureScan};
  hd_shared_capture(&callbacks,&app->stop,0);
 }
 return NULL;
}

@implementation CaptureApp
- (void)applicationDidFinishLaunching:(NSNotification *)notification {
 (void)notification;
 NSUserDefaults *defaults=[NSUserDefaults standardUserDefaults];
 [defaults registerDefaults:@{@"playCaptureAudio":@YES,@"audioGain":@-6.0,@"audioMuted":@NO,@"audioLimiter":@YES,@"previewFit":@0,@"overlayAlwaysVisible":@NO,@"recordQuality":@0}];
 atomic_init(&session,0);atomic_init(&stop,false);atomic_init(&framePending,false);
 atomic_init(&monitor,[defaults boolForKey:@"playCaptureAudio"]);
 atomic_init(&muted,[defaults boolForKey:@"audioMuted"]);
 atomic_init(&limiterOn,[defaults boolForKey:@"audioLimiter"]);
 atomic_init(&gainCentiBel,(int)lround([defaults doubleForKey:@"audioGain"]*100));
 atomic_init(&meterPeak,0.0f);
 atomic_init(&recording,false);
 pthread_mutex_init(&audioLock,NULL);pthread_mutex_init(&writerLock,NULL);
 self.imageContext=[CIContext contextWithOptions:@{kCIContextWorkingColorSpace:[NSNull null]}];

 self.window=[[NSWindow alloc] initWithContentRect:NSMakeRect(0,0,1120,662) styleMask:NSWindowStyleMaskTitled|NSWindowStyleMaskClosable|NSWindowStyleMaskMiniaturizable|NSWindowStyleMaskResizable|NSWindowStyleMaskFullSizeContentView backing:NSBackingStoreBuffered defer:NO];
 self.window.collectionBehavior=NSWindowCollectionBehaviorFullScreenPrimary;
 self.window.title=@"HD60 S Capture";self.window.minSize=NSMakeSize(640,360);self.window.delegate=self;
 self.window.titlebarAppearsTransparent=YES;self.window.titleVisibility=NSWindowTitleHidden;
 self.window.appearance=[NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];
 self.window.acceptsMouseMovedEvents=YES;
 // The picture is the whole window, so there is no title bar left to hold.
 self.window.movableByWindowBackground=YES;
 NSView *root=self.window.contentView;root.wantsLayer=YES;root.layer.backgroundColor=hex(HD_BG).CGColor;

 // Preview surface.
 self.preview=[[NSView alloc] init];self.preview.wantsLayer=YES;
 self.preview.layer.backgroundColor=hex(HD_BG).CGColor;self.preview.layer.masksToBounds=YES;
 self.picture=[CALayer layer];self.picture.actions=@{@"contents":[NSNull null],@"bounds":[NSNull null],@"position":[NSNull null]};
 self.picture.contentsGravity=kCAGravityResizeAspect;[self.preview.layer addSublayer:self.picture];
 [self.preview addTrackingArea:[[NSTrackingArea alloc] initWithRect:NSZeroRect options:NSTrackingMouseMoved|NSTrackingMouseEnteredAndExited|NSTrackingActiveAlways|NSTrackingInVisibleRect owner:self userInfo:nil]];
 NSClickGestureRecognizer *doubleClick=[[NSClickGestureRecognizer alloc] initWithTarget:self action:@selector(fillScreen:)];
 doubleClick.numberOfClicksRequired=2;[self.preview addGestureRecognizer:doubleClick];

 // Status placeholder: the same signal-chain frame the OBS source draws.
 self.placeholder=[[NSImageView alloc] init];
 self.placeholder.imageScaling=NSImageScaleAxesIndependently;
 [self.preview addSubview:self.placeholder];self.placeholder.translatesAutoresizingMaskIntoConstraints=NO;
 [NSLayoutConstraint activateConstraints:@[[self.placeholder.leadingAnchor constraintEqualToAnchor:self.preview.leadingAnchor],[self.placeholder.trailingAnchor constraintEqualToAnchor:self.preview.trailingAnchor],[self.placeholder.topAnchor constraintEqualToAnchor:self.preview.topAnchor],[self.placeholder.bottomAnchor constraintEqualToAnchor:self.preview.bottomAnchor]]];

 // Floating control bar over the video.
 self.recordButton=iconButton(@"circle.fill",@"Record",self,@selector(toggleRecording:));
 self.recordButton.symbolConfiguration=[NSImageSymbolConfiguration configurationWithPointSize:11 weight:NSFontWeightRegular];
 self.elapsed=label(@"Record",13,NSFontWeightSemibold,hex(HD_TEXT));
 self.elapsed.font=[NSFont monospacedDigitSystemFontOfSize:13 weight:NSFontWeightSemibold];
 // Record and its clock share a shape, which turns red while a movie is being
 // written. It is the one thing on the module that must be seen at a glance.
 NSStackView *recordGroup=[NSStackView stackViewWithViews:@[self.recordButton,self.elapsed]];
 recordGroup.spacing=0;recordGroup.alignment=NSLayoutAttributeCenterY;recordGroup.wantsLayer=YES;recordGroup.layer.cornerRadius=6;
 recordGroup.layer.backgroundColor=hex(HD_PLATE_UP).CGColor;recordGroup.edgeInsets=NSEdgeInsetsMake(0,2,0,12);
 [recordGroup addGestureRecognizer:[[NSClickGestureRecognizer alloc] initWithTarget:self action:@selector(recordGroupClicked:)]];
 self.recordGroup=recordGroup;
 self.pauseButton=iconButton(@"pause.fill",@"Pause capture",self,@selector(toggleCapture:));
 self.audioButton=iconButton(atomic_load(&monitor)?@"speaker.wave.2.fill":@"speaker.slash.fill",@"Play capture audio",self,@selector(toggleAudio:));
 self.meter=[[HDMeter alloc] init];self.meter.toolTip=@"Input peak level (before gain)";self.meter.accessibilityLabel=@"Input peak level";
 NSButton *gear=iconButton(@"slider.horizontal.3",@"Capture settings",self,@selector(showSettings:));
 self.fullScreenButton=iconButton(@"arrow.up.left.and.arrow.down.right",@"Full screen",self,@selector(toggleFullScreen:));
 NSBox *divider=[[NSBox alloc] init],*divider2=[[NSBox alloc] init];
 for(NSBox *line in @[divider,divider2]) { line.boxType=NSBoxSeparator;[line.heightAnchor constraintEqualToConstant:18].active=YES; }
 NSStackView *controls=[NSStackView stackViewWithViews:@[recordGroup,divider,self.pauseButton,self.audioButton,self.meter,divider2,gear,self.fullScreenButton]];
 controls.spacing=4;controls.alignment=NSLayoutAttributeCenterY;controls.edgeInsets=NSEdgeInsetsMake(8,8,8,8);
 // Three groups, spaced apart: what is being saved, what is playing, how it is shown.
 [controls setCustomSpacing:10 afterView:recordGroup];[controls setCustomSpacing:10 afterView:divider];
 [controls setCustomSpacing:10 afterView:self.meter];[controls setCustomSpacing:10 afterView:divider2];
 self.overlay=plate(controls,10);
 [self.preview addSubview:self.overlay];self.overlay.translatesAutoresizingMaskIntoConstraints=NO;
 [NSLayoutConstraint activateConstraints:@[[self.overlay.centerXAnchor constraintEqualToAnchor:self.preview.centerXAnchor],[self.overlay.bottomAnchor constraintEqualToAnchor:self.preview.bottomAnchor constant:-20]]];

 // A rebuilt app on disk keeps running as the old one until it is relaunched,
 // which is how an old binary quietly kept serving after an update. Say so in
 // the picture, where it cannot be missed, and offer the one action that fixes it.
 self.updateLabel=label(@"",12,NSFontWeightMedium,NSColor.whiteColor);
 NSButton *relaunch=[NSButton buttonWithTitle:@"Relaunch" target:self action:@selector(relaunchForUpdate:)];
 relaunch.controlSize=NSControlSizeSmall;relaunch.keyEquivalent=@"\r";
 NSStackView *updateRow=[NSStackView stackViewWithViews:@[self.updateLabel,relaunch]];
 updateRow.spacing=12;updateRow.alignment=NSLayoutAttributeCenterY;
 updateRow.edgeInsets=NSEdgeInsetsMake(8,14,8,10);
 updateRow.wantsLayer=YES;updateRow.layer.cornerRadius=6;
 updateRow.layer.backgroundColor=hex(HD_AMBER).CGColor;
 self.updateLabel.textColor=[NSColor colorWithWhite:.08 alpha:1];
 self.updateBar=updateRow;self.updateBar.hidden=YES;
 [self.preview addSubview:self.updateBar];self.updateBar.translatesAutoresizingMaskIntoConstraints=NO;
 [NSLayoutConstraint activateConstraints:@[[self.updateBar.centerXAnchor constraintEqualToAnchor:self.preview.centerXAnchor],[self.updateBar.topAnchor constraintEqualToAnchor:self.preview.topAnchor constant:15]]];

 // Top strip: the card's identity on the left, clear of the window buttons, and
 // what it is doing on the right. Hidden in full screen, where only the picture matters.
 NSImageView *mark=[NSImageView imageViewWithImage:markImage(20)];
 [mark.widthAnchor constraintEqualToConstant:20].active=YES;[mark.heightAnchor constraintEqualToConstant:20].active=YES;
 NSTextField *heading=label(@"HD60 S Capture",13,NSFontWeightSemibold,hex(HD_TEXT));heading.lineBreakMode=NSLineBreakByClipping;
 [heading setContentCompressionResistancePriority:NSLayoutPriorityRequired forOrientation:NSLayoutConstraintOrientationHorizontal];
 self.mode=label(cardLine(),12,NSFontWeightRegular,hex(HD_MUTE));
 self.mode.font=[NSFont monospacedDigitSystemFontOfSize:12 weight:NSFontWeightRegular];self.mode.lineBreakMode=NSLineBreakByTruncatingMiddle;
 [self.mode setContentCompressionResistancePriority:500 forOrientation:NSLayoutConstraintOrientationHorizontal];
 NSStackView *identity=[NSStackView stackViewWithViews:@[mark,heading,self.mode]];
 identity.spacing=8;identity.alignment=NSLayoutAttributeCenterY;

 self.badgeDot=[[NSView alloc] init];self.badgeDot.wantsLayer=YES;self.badgeDot.layer.cornerRadius=4;
 [self.badgeDot.widthAnchor constraintEqualToConstant:8].active=YES;[self.badgeDot.heightAnchor constraintEqualToConstant:8].active=YES;
 self.badge=label(@"Connecting",12,NSFontWeightSemibold,hex(HD_TEXT));self.badge.lineBreakMode=NSLineBreakByClipping;
 NSStackView *badgeRow=[NSStackView stackViewWithViews:@[self.badgeDot,self.badge]];badgeRow.spacing=8;badgeRow.alignment=NSLayoutAttributeCenterY;
 self.badgeRow=badgeRow;
 self.topStrip=[[NSView alloc] init];self.topStrip.wantsLayer=YES;self.topStrip.layer.backgroundColor=hex(HD_BG).CGColor;
 // The strip covers the real title bar, so it answers for the title bar's double-click.
 NSClickGestureRecognizer *stripClick=[[NSClickGestureRecognizer alloc] initWithTarget:self action:@selector(fillScreen:)];
 stripClick.numberOfClicksRequired=2;[self.topStrip addGestureRecognizer:stripClick];
 [self setBadge:@"Connecting" tint:hex(HD_MUTE)];

 // The input's facts apart, because they change apart: resolution can change
 // while the audio rate holds, and a single run-together line hides that.
 self.sizeChip=fact();self.rateChip=fact();self.audioChip=fact();
 self.chips=[NSStackView stackViewWithViews:@[self.sizeChip,hairline(),self.rateChip,hairline(),self.audioChip]];
 self.chips.spacing=9;self.chips.alignment=NSLayoutAttributeCenterY;self.chips.hidden=YES;
 NSStackView *state=[NSStackView stackViewWithViews:@[self.chips,badgeRow]];
 state.spacing=12;state.alignment=NSLayoutAttributeCenterY;

 for(NSView *v in @[identity,state]) { [self.topStrip addSubview:v];v.translatesAutoresizingMaskIntoConstraints=NO; }
 for(NSView *v in @[self.preview,self.topStrip]) { [root addSubview:v];v.translatesAutoresizingMaskIntoConstraints=NO; }
 // The picture starts under the strip, so nothing ever covers the top of the game.
 self.stripHeight=32;
 self.previewTop=[self.preview.topAnchor constraintEqualToAnchor:root.topAnchor constant:self.stripHeight];
 self.stripHeightConstraint=[self.topStrip.heightAnchor constraintEqualToConstant:self.stripHeight];
 [NSLayoutConstraint activateConstraints:@[
  self.previewTop,self.stripHeightConstraint,[self.preview.leadingAnchor constraintEqualToAnchor:root.leadingAnchor],[self.preview.trailingAnchor constraintEqualToAnchor:root.trailingAnchor],[self.preview.bottomAnchor constraintEqualToAnchor:root.bottomAnchor],
  [self.topStrip.leadingAnchor constraintEqualToAnchor:root.leadingAnchor],[self.topStrip.trailingAnchor constraintEqualToAnchor:root.trailingAnchor],[self.topStrip.topAnchor constraintEqualToAnchor:root.topAnchor],
  [identity.leadingAnchor constraintEqualToAnchor:self.topStrip.leadingAnchor constant:84],[identity.centerYAnchor constraintEqualToAnchor:self.topStrip.centerYAnchor],
  [state.trailingAnchor constraintEqualToAnchor:self.topStrip.trailingAnchor constant:-14],[state.centerYAnchor constraintEqualToAnchor:self.topStrip.centerYAnchor],
  [state.leadingAnchor constraintGreaterThanOrEqualToAnchor:identity.trailingAnchor constant:12]]];
 [self setRecordAvailable:NO];

 self.launchVersion=[self versionOnDisk];
 // Started only with a feed to check. Sparkle logs an error and schedules
 // nothing without one, and a build with no feed configured is the normal
 // state of a working copy.
 self.updater=[[SPUStandardUpdaterController alloc] initWithStartingUpdater:NO updaterDelegate:self userDriverDelegate:nil];
 // Checked at every launch as well as on Sparkle's three-hour schedule: the
 // app is opened to capture something, and that is when an old driver hurts.
 // Only while automatic checks are on, so turning them off is respected.
 if([self updateFeed].length) {
  [self.updater startUpdater];
  if(self.updater.updater.automaticallyChecksForUpdates) [self.updater.updater checkForUpdatesInBackground];
 }
 [self buildMenu];
 [self applyFit:(int)[defaults integerForKey:@"previewFit"]];
 [self.window center];[self.window makeKeyAndOrderFront:nil];[NSApp activateIgnoringOtherApps:YES];
 // The window buttons move between macOS versions, so the strip is sized from
 // where they really are: its text then shares their centre line.
 NSButton *close=[self.window standardWindowButton:NSWindowCloseButton];
 if(close) {
  CGFloat centre=self.window.frame.size.height-NSMidY([close convertRect:close.bounds toView:nil]);
  self.stripHeight=round(2*centre);self.previewTop.constant=self.stripHeight;self.stripHeightConstraint.constant=self.stripHeight;
 }
 self.watchdog=[NSTimer scheduledTimerWithTimeInterval:.5 target:self selector:@selector(tick:) userInfo:nil repeats:YES];
 self.meterTimer=[NSTimer scheduledTimerWithTimeInterval:1/20.0 target:self selector:@selector(meterTick:) userInfo:nil repeats:YES];
 [self startCapture];
 // Offered once the window is up, so the sheet has something to attach to.
 // After an update the app comes back as a new version, so this is where the
 // OBS source is brought along with it. It is a no-op once the two agree.
 dispatch_after(dispatch_time(DISPATCH_TIME_NOW,(int64_t)(1.2*NSEC_PER_SEC)),dispatch_get_main_queue(),^{
  if(!self.closing) HDSyncOBSPlugin(self.window,NO);
 });
}
- (void)setBadge:(NSString *)text tint:(NSColor *)tint {
 self.badge.stringValue=text;self.badgeDot.layer.backgroundColor=tint.CGColor;
}
/* Recording needs a picture. Off, not hidden, so the module keeps its shape. */
- (void)setRecordAvailable:(BOOL)available {
 BOOL rec=atomic_load(&recording),on=available||rec;
 self.recordButton.enabled=on;
 self.recordButton.contentTintColor=rec?NSColor.whiteColor:on?hex(HD_RED):hex(HD_MUTE);
 self.elapsed.textColor=rec?NSColor.whiteColor:on?hex(HD_TEXT):hex(HD_MUTE);
}
- (void)recordGroupClicked:(NSClickGestureRecognizer *)click { (void)click;if(self.recordButton.enabled) [self toggleRecording:nil]; }
- (void)openSource:(id)sender { (void)sender;[NSWorkspace.sharedWorkspace openURL:[NSURL URLWithString:@"https://github.com/koels/hd60s-capture"]]; }
- (void)showAbout:(id)sender {
 (void)sender;
 if(!self.aboutWindow) {
  NSWindow *window=[[HDSettingsWindow alloc] initWithContentRect:NSMakeRect(0,0,520,320) styleMask:NSWindowStyleMaskTitled|NSWindowStyleMaskClosable|NSWindowStyleMaskFullSizeContentView backing:NSBackingStoreBuffered defer:NO];
  window.titlebarAppearsTransparent=YES;window.titleVisibility=NSWindowTitleHidden;window.title=@"About HD60 S Capture";window.releasedWhenClosed=NO;
  window.appearance=[NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];window.movableByWindowBackground=YES;
  NSView *root=window.contentView;root.wantsLayer=YES;root.layer.backgroundColor=hex(HD_BG).CGColor;
  NSImageView *icon=[NSImageView imageViewWithImage:NSApp.applicationIconImage];icon.imageScaling=NSImageScaleProportionallyUpOrDown;
  NSTextField *name=label(@"HD60 S Capture",26,NSFontWeightBold,hex(HD_TEXT));
  NSTextField *version=label([NSString stringWithFormat:@"Version %@",self.launchVersion?:@"unknown"],13,NSFontWeightMedium,hex(HD_MUTE));
  NSTextField *what=label(@"Talks to the Elgato HD60 S directly over USB, with no kernel extension and no Elgato software.",13,NSFontWeightRegular,hex(HD_TEXT));
  NSTextField *legal=label(@"Independent project under GPL-2.0. Not made or endorsed by Elgato.",12,NSFontWeightRegular,hex(HD_MUTE));
  what.preferredMaxLayoutWidth=legal.preferredMaxLayoutWidth=290;
  NSButton *update=[NSButton buttonWithTitle:@"Check for Updates" target:self action:@selector(checkForUpdates:)];
  NSButton *source=[NSButton buttonWithTitle:@"Source Code" target:self action:@selector(openSource:)];
  NSStackView *buttons=[NSStackView stackViewWithViews:@[update,source]];buttons.spacing=8;
  NSStackView *column=[NSStackView stackViewWithViews:@[name,version,what,legal,buttons]];
  column.orientation=NSUserInterfaceLayoutOrientationVertical;column.alignment=NSLayoutAttributeLeading;column.spacing=4;
  [column setCustomSpacing:14 afterView:version];[column setCustomSpacing:10 afterView:what];[column setCustomSpacing:18 afterView:legal];
  for(NSView *v in @[icon,column]) { [root addSubview:v];v.translatesAutoresizingMaskIntoConstraints=NO; }
  [NSLayoutConstraint activateConstraints:@[
   [icon.leadingAnchor constraintEqualToAnchor:root.leadingAnchor constant:26],[icon.centerYAnchor constraintEqualToAnchor:root.centerYAnchor constant:10],[icon.widthAnchor constraintEqualToConstant:148],[icon.heightAnchor constraintEqualToConstant:148],
   [column.leadingAnchor constraintEqualToAnchor:root.leadingAnchor constant:196],[column.trailingAnchor constraintLessThanOrEqualToAnchor:root.trailingAnchor constant:-30],[column.centerYAnchor constraintEqualToAnchor:root.centerYAnchor constant:10]]];
  [window center];
  self.aboutWindow=window;
 }
 [self.aboutWindow makeKeyAndOrderFront:nil];
}
- (void)buildMenu {
 NSMenu *menu=[[NSMenu alloc] init];
 NSMenuItem *appItem=[[NSMenuItem alloc] init];[menu addItem:appItem];
 NSMenu *appMenu=[[NSMenu alloc] init];
 NSMenuItem *updates=[[NSMenuItem alloc] initWithTitle:@"Check for Updates\u2026" action:@selector(checkForUpdates:) keyEquivalent:@""];
 updates.target=self;[appMenu addItem:updates];
 NSMenuItem *settings=[[NSMenuItem alloc] initWithTitle:@"Settings…" action:@selector(showSettings:) keyEquivalent:@","];settings.target=self;[appMenu insertItem:settings atIndex:0];
 [appMenu insertItem:[NSMenuItem separatorItem] atIndex:1];
 NSMenuItem *about=[[NSMenuItem alloc] initWithTitle:@"About HD60 S Capture" action:@selector(showAbout:) keyEquivalent:@""];about.target=self;[appMenu insertItem:about atIndex:0];
 [appMenu insertItem:[NSMenuItem separatorItem] atIndex:1];
 [appMenu addItem:[NSMenuItem separatorItem]];
 [appMenu addItemWithTitle:@"Quit HD60 S Capture" action:@selector(terminate:) keyEquivalent:@"q"];appItem.submenu=appMenu;
 NSMenuItem *viewItem=[NSMenuItem new];[menu addItem:viewItem];
 NSMenu *viewMenu=[[NSMenu alloc] initWithTitle:@"View"];viewItem.title=@"View";viewItem.submenu=viewMenu;
 NSMenuItem *full=[[NSMenuItem alloc] initWithTitle:@"Toggle Full Screen" action:@selector(toggleFullScreen:) keyEquivalent:@"f"];
 full.target=self;full.keyEquivalentModifierMask=NSEventModifierFlagControl|NSEventModifierFlagCommand;[viewMenu addItem:full];
 NSMenuItem *fill=[[NSMenuItem alloc] initWithTitle:@"Fill Screen" action:@selector(fillScreen:) keyEquivalent:@""];fill.target=self;[viewMenu addItem:fill];
 NSMenuItem *pause=[[NSMenuItem alloc] initWithTitle:@"Pause Capture" action:@selector(toggleCapture:) keyEquivalent:@" "];pause.target=self;pause.keyEquivalentModifierMask=0;[viewMenu addItem:pause];
 [viewMenu addItem:[NSMenuItem separatorItem]];
 NSMenuItem *record=[[NSMenuItem alloc] initWithTitle:@"Start Recording" action:@selector(toggleRecording:) keyEquivalent:@"r"];record.target=self;[viewMenu addItem:record];
 NSMenuItem *reveal=[[NSMenuItem alloc] initWithTitle:@"Show Recordings" action:@selector(showRecordings:) keyEquivalent:@"R"];reveal.target=self;[viewMenu addItem:reveal];
 [viewMenu addItem:[NSMenuItem separatorItem]];
 NSMenuItem *prefs=[[NSMenuItem alloc] initWithTitle:@"Capture Settings" action:@selector(showSettings:) keyEquivalent:@""];prefs.target=self;[viewMenu addItem:prefs];
 NSApp.mainMenu=menu;
}

#pragma mark - Settings

- (void)layoutPicture {
 NSRect bounds=self.preview.bounds,rect=bounds;
 if(haveLiveMode) {
  NSUserDefaults *defaults=NSUserDefaults.standardUserDefaults;
  NSInteger fit=[defaults integerForKey:@"previewFit"];
  double aspect=hd_display_aspect(liveMode.width,liveMode.height,(int)[defaults integerForKey:@"displayAspect"]);
  if(fit!=2 && bounds.size.height>0) {
   BOOL byWidth=fit==1?bounds.size.width/bounds.size.height>aspect:bounds.size.width/bounds.size.height<aspect;
   if(byWidth)rect.size.height=rect.size.width/aspect;
   else rect.size.width=rect.size.height*aspect;
   rect.origin.x+=(bounds.size.width-rect.size.width)/2;
   rect.origin.y+=(bounds.size.height-rect.size.height)/2;
  }
 }
 [CATransaction begin];[CATransaction setDisableActions:YES];
 self.picture.contentsGravity=kCAGravityResize;self.picture.frame=rect;
 [CATransaction commit];
}
- (void)applyFit:(int)index {
 [[NSUserDefaults standardUserDefaults] setInteger:index forKey:@"previewFit"];
 [self layoutPicture];
}
- (void)aspectChanged:(NSSegmentedControl *)sender {
 [[NSUserDefaults standardUserDefaults] setInteger:sender.selectedSegment forKey:@"displayAspect"];
 [self layoutPicture];
}
- (void)fitChanged:(NSSegmentedControl *)sender { [self applyFit:(int)sender.selectedSegment]; }
- (void)gainChanged:(NSSlider *)sender {
 atomic_store(&gainCentiBel,(int)lround(sender.doubleValue*100));
 [[NSUserDefaults standardUserDefaults] setDouble:sender.doubleValue forKey:@"audioGain"];
 self.gainReadout.stringValue=[NSString stringWithFormat:@"%+.1f dB",sender.doubleValue];
}
- (void)muteChanged:(NSButton *)sender {
 atomic_store(&muted,sender.state==NSControlStateValueOn);
 [[NSUserDefaults standardUserDefaults] setBool:atomic_load(&muted) forKey:@"audioMuted"];
}
- (void)limiterChanged:(NSButton *)sender {
 atomic_store(&limiterOn,sender.state==NSControlStateValueOn);
 [[NSUserDefaults standardUserDefaults] setBool:atomic_load(&limiterOn) forKey:@"audioLimiter"];
}
- (void)monitorChanged:(NSButton *)sender {
 bool on=sender.state==NSControlStateValueOn;
 if(on!=atomic_load(&monitor)) [self toggleAudio:nil];
}
- (void)overlayAlwaysChanged:(NSButton *)sender {
 [[NSUserDefaults standardUserDefaults] setBool:sender.state==NSControlStateValueOn forKey:@"overlayAlwaysVisible"];
 if(sender.state==NSControlStateValueOn) [self showOverlay];
}
- (void)qualityChanged:(NSSegmentedControl *)sender {
 [[NSUserDefaults standardUserDefaults] setInteger:sender.selectedSegment forKey:@"recordQuality"];
}
- (void)chooseRecordingFolder:(id)sender {
 (void)sender;
 NSOpenPanel *panel=[NSOpenPanel openPanel];
 panel.canChooseDirectories=YES;panel.canChooseFiles=NO;panel.canCreateDirectories=YES;
 panel.prompt=@"Use Folder";panel.directoryURL=[self recordingsFolder];
 [panel beginSheetModalForWindow:self.settingsWindow completionHandler:^(NSModalResponse response) {
  if(response!=NSModalResponseOK || !panel.URL) return;
  [[NSUserDefaults standardUserDefaults] setURL:panel.URL forKey:@"recordingFolder"];
  self.recordingFolderLabel.stringValue=panel.URL.path;
 }];
}
- (void)addSourceToOBS:(id)sender { (void)sender;HDSyncOBSPlugin(self.settingsWindow?:self.window,YES); }
- (void)refreshCaptureSummary {
 if(!self.settingsWindow.isVisible || !self.cardValue) return;
 int speed=-1,product=hd_device_find(&speed);
 BOOL slow=product>0 && speed>=0 && speed<HD_SPEED_SUPER;
 self.cardValue.stringValue=product==0x76?@"HD60 S, revision 4":product>0?[NSString stringWithFormat:@"HD60 S, older revision %04x. Untested: it may not work",product]:@"Not found on USB";
 self.linkValue.stringValue=product<=0||speed<0?@"None":slow?@"USB 2.0 · 480 Mb/s, needs USB 3":@"USB 3";
 self.linkValue.textColor=slow?hex(HD_AMBER):hex(HD_TEXT);
 self.signalValue.stringValue=self.chips.hidden?self.badge.stringValue:[NSString stringWithFormat:@"%@ at %@, %@",self.sizeChip.stringValue,self.rateChip.stringValue,self.audioChip.stringValue];
 self.slowLinkBanner.hidden=!slow;
}
static NSTextField *settingsNote(NSString *text) {
 NSTextField *note=label(text,12,NSFontWeightRegular,hex(HD_MUTE));
 // The width a pane actually lays this out at, so the height the pane reports
 // is the height the text really needs and the last line is not cut off.
 note.preferredMaxLayoutWidth=SETTINGS_WIDTH-2*SETTINGS_INSET;
 return note;
}
/* One setting: its name in a fixed column, its control beside it, a rule under. */
static NSView *settingsRow(NSString *name,NSView *control) {
 NSTextField *title=label(name,13,NSFontWeightRegular,hex(HD_TEXT));
 [title.widthAnchor constraintEqualToConstant:150].active=YES;
 if([control isKindOfClass:NSSegmentedControl.class]) ((NSSegmentedControl *)control).selectedSegmentBezelColor=hex(HD_LINE);
 NSStackView *row=[NSStackView stackViewWithViews:@[title,control]];
 row.spacing=12;row.alignment=NSLayoutAttributeCenterY;row.edgeInsets=NSEdgeInsetsMake(12,0,12,0);
 NSView *rule=[[NSView alloc] init];rule.wantsLayer=YES;rule.layer.backgroundColor=hex(HD_LINE).CGColor;
 [row addSubview:rule];rule.translatesAutoresizingMaskIntoConstraints=NO;
 [NSLayoutConstraint activateConstraints:@[[row.widthAnchor constraintEqualToConstant:SETTINGS_WIDTH-2*SETTINGS_INSET],[rule.leadingAnchor constraintEqualToAnchor:row.leadingAnchor],[rule.trailingAnchor constraintEqualToAnchor:row.trailingAnchor],[rule.bottomAnchor constraintEqualToAnchor:row.bottomAnchor],[rule.heightAnchor constraintEqualToConstant:1]]];
 return row;
}
static NSButton *settingsCheck(NSString *caption,id target,SEL action,BOOL on) {
 NSButton *box=[NSButton checkboxWithTitle:caption target:target action:action];
 box.state=on?NSControlStateValueOn:NSControlStateValueOff;box.contentTintColor=hex(HD_AMBER);
 // The tint also colours the title, and the accent is for the box alone.
 box.attributedTitle=[[NSAttributedString alloc] initWithString:caption attributes:@{NSFontAttributeName:[NSFont systemFontOfSize:13],NSForegroundColorAttributeName:hex(HD_MUTE)}];
 return box;
}
- (NSViewController *)paneTitled:(NSString *)title symbol:(NSString *)symbol rows:(NSArray<NSView *> *)rows {
 NSTextField *heading=label(title,24,NSFontWeightBold,hex(HD_TEXT));
 NSStackView *pane=[NSStackView stackViewWithViews:[@[heading] arrayByAddingObjectsFromArray:rows]];
 pane.orientation=NSUserInterfaceLayoutOrientationVertical;pane.alignment=NSLayoutAttributeLeading;
 pane.spacing=0;pane.edgeInsets=NSEdgeInsetsMake(36,SETTINGS_INSET,24,SETTINGS_INSET);
 [pane setCustomSpacing:10 afterView:heading];
 if(rows.count>1) [pane setCustomSpacing:14 afterView:rows[rows.count-2]];
 NSViewController *controller=[[NSViewController alloc] init];
 controller.view=pane;controller.title=title;
 // Each pane is only as tall as its own rows, so the window is not mostly empty.
 // Measured at the width it will really have: a wrapped label reports a
 // one-line height until something pins the width, and the last lines of the
 // explanatory notes then fall outside the window.
 NSLayoutConstraint *width=[pane.widthAnchor constraintEqualToConstant:SETTINGS_WIDTH];
 width.active=YES;
 [pane layoutSubtreeIfNeeded];
 controller.preferredContentSize=NSMakeSize(SETTINGS_WIDTH,ceil(pane.fittingSize.height));
 width.active=NO;
 // Carried here because NSTabViewController makes the tab item, not this method.
 controller.representedObject=symbol;
 return controller;
}
- (NSViewController *)buildAudioPane {
 NSUserDefaults *defaults=NSUserDefaults.standardUserDefaults;
 NSButton *play=settingsCheck(@"",self,@selector(monitorChanged:),atomic_load(&monitor));
 play.accessibilityLabel=@"Play through Mac";
 double gain=[defaults doubleForKey:@"audioGain"];
 self.gainSlider=[NSSlider sliderWithValue:gain minValue:-30 maxValue:6 target:self action:@selector(gainChanged:)];
 self.gainSlider.trackFillColor=hex(HD_AMBER);self.gainSlider.accessibilityLabel=@"Gain";
 self.gainReadout=label([NSString stringWithFormat:@"%+.1f dB",gain],13,NSFontWeightMedium,hex(HD_TEXT));
 self.gainReadout.font=[NSFont monospacedDigitSystemFontOfSize:13 weight:NSFontWeightMedium];
 [self.gainReadout.widthAnchor constraintEqualToConstant:62].active=YES;self.gainReadout.alignment=NSTextAlignmentRight;
 [self.gainSlider.widthAnchor constraintEqualToConstant:220].active=YES;
 NSStackView *gainRow=[NSStackView stackViewWithViews:@[self.gainSlider,self.gainReadout]];
 gainRow.spacing=10;gainRow.alignment=NSLayoutAttributeCenterY;
 NSButton *mute=settingsCheck(@"The recording keeps its sound",self,@selector(muteChanged:),atomic_load(&muted));
 NSButton *limiter=settingsCheck(@"Hold peaks under -1 dBFS",self,@selector(limiterChanged:),atomic_load(&limiterOn));
 self.settingsMeter=[[HDMeter alloc] init];self.settingsMeter.accessibilityLabel=@"Input peak level";
 self.peakReadout=label(@"Peak: none",12,NSFontWeightRegular,hex(HD_MUTE));
 self.peakReadout.font=[NSFont monospacedDigitSystemFontOfSize:12 weight:NSFontWeightRegular];
 NSStackView *peakRow=[NSStackView stackViewWithViews:@[self.settingsMeter,self.peakReadout]];
 peakRow.spacing=12;peakRow.alignment=NSLayoutAttributeCenterY;
 return [self paneTitled:@"Audio" symbol:@"speaker.wave.2" rows:@[settingsRow(@"Play through Mac",play),settingsRow(@"Gain",gainRow),settingsRow(@"Mute playback",mute),settingsRow(@"Limiter",limiter),settingsRow(@"Input peak",peakRow),
  settingsNote(@"Gain is applied before the meter reading above, to playback, and to recordings.")]];
}
- (NSViewController *)buildVideoPane {
 NSUserDefaults *defaults=NSUserDefaults.standardUserDefaults;
 NSSegmentedControl *fit=[NSSegmentedControl segmentedControlWithLabels:@[@"Fit",@"Fill",@"Stretch"] trackingMode:NSSegmentSwitchTrackingSelectOne target:self action:@selector(fitChanged:)];
 fit.selectedSegment=[defaults integerForKey:@"previewFit"];
 NSSegmentedControl *aspect=[NSSegmentedControl segmentedControlWithLabels:@[@"Auto",@"4:3",@"16:9"] trackingMode:NSSegmentSwitchTrackingSelectOne target:self action:@selector(aspectChanged:)];
 aspect.selectedSegment=[defaults integerForKey:@"displayAspect"];
 NSButton *keepBar=settingsCheck(@"Keep the control bar on screen",self,@selector(overlayAlwaysChanged:),[defaults boolForKey:@"overlayAlwaysVisible"]);
 return [self paneTitled:@"Video" symbol:@"rectangle.on.rectangle" rows:@[settingsRow(@"Picture",fit),settingsRow(@"Aspect ratio",aspect),settingsRow(@"Full screen",keepBar),
  settingsNote(@"Auto displays SD video as 4:3. Select 16:9 for anamorphic widescreen. Fit preserves that shape, Fill crops, and Stretch fills the window. Aspect ratio applies to preview.")]];
}
- (NSViewController *)buildRecordingPane {
 NSUserDefaults *defaults=NSUserDefaults.standardUserDefaults;
 self.recordingFolderLabel=label([self recordingsFolder].path,13,NSFontWeightMedium,hex(HD_TEXT));
 self.recordingFolderLabel.lineBreakMode=NSLineBreakByTruncatingMiddle;
 [self.recordingFolderLabel.widthAnchor constraintEqualToConstant:152].active=YES;
 NSButton *change=[NSButton buttonWithTitle:@"Change…" target:self action:@selector(chooseRecordingFolder:)];
 NSButton *reveal=[NSButton buttonWithTitle:@"Show" target:self action:@selector(showRecordings:)];
 NSStackView *folderRow=[NSStackView stackViewWithViews:@[self.recordingFolderLabel,change,reveal]];
 folderRow.spacing=8;folderRow.alignment=NSLayoutAttributeCenterY;
 NSSegmentedControl *quality=[NSSegmentedControl segmentedControlWithLabels:@[@"Standard",@"High"] trackingMode:NSSegmentSwitchTrackingSelectOne target:self action:@selector(qualityChanged:)];
 quality.selectedSegment=[defaults integerForKey:@"recordQuality"];
 return [self paneTitled:@"Recording" symbol:@"record.circle" rows:@[settingsRow(@"Save movies to",folderRow),settingsRow(@"Quality",quality),
  settingsNote(@"H.264 and AAC in a QuickTime movie, at the input's own resolution and frame rate, through the Apple silicon encoder. High roughly doubles the bitrate, and the setting applies to the next recording.")]];
}
- (NSViewController *)buildCapturePane {
 self.cardValue=label(@"Checking the card…",13,NSFontWeightMedium,hex(HD_TEXT));
 self.linkValue=label(@"",13,NSFontWeightMedium,hex(HD_TEXT));
 self.signalValue=label(@"",13,NSFontWeightMedium,hex(HD_TEXT));
 for(NSTextField *value in @[self.cardValue,self.linkValue,self.signalValue]) { value.font=[NSFont monospacedDigitSystemFontOfSize:13 weight:NSFontWeightMedium];value.preferredMaxLayoutWidth=SETTINGS_WIDTH-2*SETTINGS_INSET-162; }
 NSTextField *warning=label(@"Connected at USB 2.0 speed, which can't carry the card's video. Use a port on the Mac and a cable rated for USB 3.0 (5 Gb/s).",13,NSFontWeightRegular,hex(HD_TEXT));
 warning.preferredMaxLayoutWidth=SETTINGS_WIDTH-2*SETTINGS_INSET-24;
 NSStackView *banner=[NSStackView stackViewWithViews:@[warning]];
 banner.edgeInsets=NSEdgeInsetsMake(10,12,10,12);banner.wantsLayer=YES;banner.layer.cornerRadius=6;
 banner.layer.backgroundColor=[hex(HD_AMBER) colorWithAlphaComponent:.2].CGColor;
 // Left showing while the pane is measured, so the window has room for it;
 // refreshCaptureSummary hides it before the window is seen.
 self.slowLinkBanner=banner;
 NSButton *obs=[NSButton buttonWithTitle:@"Update the source in OBS now" target:self action:@selector(addSourceToOBS:)];
 return [self paneTitled:@"Device" symbol:@"cable.connector" rows:@[banner,settingsRow(@"Card",self.cardValue),settingsRow(@"USB link",self.linkValue),settingsRow(@"Signal",self.signalValue),settingsRow(@"OBS source",obs),
  settingsNote(@"One bundled service owns the card and is the driver, so this app and the OBS source both receive from it. When this app updates, OBS shows a short gap while the new driver takes over, then carries on; it is never closed.")]];
}
- (void)selectPane:(NSButton *)sender {
 [self.settingsPanes enumerateObjectsUsingBlock:^(NSView *pane,NSUInteger i,BOOL *halt) { (void)halt;pane.hidden=(NSInteger)i!=sender.tag; }];
 for(NSButton *tab in self.settingsTabs) {
  BOOL on=tab==sender;
  NSMutableParagraphStyle *inset=[[NSMutableParagraphStyle alloc] init];inset.firstLineHeadIndent=inset.headIndent=12;
  tab.attributedTitle=[[NSAttributedString alloc] initWithString:tab.title attributes:@{NSFontAttributeName:[NSFont systemFontOfSize:13 weight:on?NSFontWeightSemibold:NSFontWeightRegular],NSForegroundColorAttributeName:on?hex(HD_TEXT):hex(HD_MUTE),NSParagraphStyleAttributeName:inset}];
  tab.layer.backgroundColor=on?hex(HD_PLATE_UP).CGColor:NSColor.clearColor.CGColor;
 }
}
- (void)showSettings:(id)sender {
 (void)sender;
 [self showOverlay];
 if(!self.settingsWindow) {
  NSArray<NSViewController *> *panes=@[[self buildAudioPane],[self buildVideoPane],[self buildRecordingPane],[self buildCapturePane]];
  // The window takes its height once and keeps it, so every pane is given the
  // tallest pane's height: otherwise the longest note is cut off, and the
  // window would jump about on each tab if it did resize.
  CGFloat tallest=0;
  for(NSViewController *pane in panes) tallest=fmax(tallest,pane.preferredContentSize.height);
  NSWindow *window=[[HDSettingsWindow alloc] initWithContentRect:NSMakeRect(0,0,SETTINGS_RAIL+SETTINGS_WIDTH,tallest) styleMask:NSWindowStyleMaskTitled|NSWindowStyleMaskClosable|NSWindowStyleMaskFullSizeContentView backing:NSBackingStoreBuffered defer:NO];
  window.titlebarAppearsTransparent=YES;window.titleVisibility=NSWindowTitleHidden;
  window.title=@"HD60 S Capture Settings";
  window.appearance=[NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];
  window.releasedWhenClosed=NO;
  NSView *root=window.contentView;root.wantsLayer=YES;root.layer.backgroundColor=hex(HD_BG).CGColor;
  NSMutableArray<NSButton *> *tabs=[NSMutableArray array];NSMutableArray<NSView *> *views=[NSMutableArray array];
  for(NSViewController *pane in panes) {
   NSButton *tab=[NSButton buttonWithTitle:pane.title target:self action:@selector(selectPane:)];
   tab.bordered=NO;tab.tag=(NSInteger)tabs.count;tab.wantsLayer=YES;tab.layer.cornerRadius=5;
   [tab.widthAnchor constraintEqualToConstant:SETTINGS_RAIL-18].active=YES;[tab.heightAnchor constraintEqualToConstant:30].active=YES;
   [tabs addObject:tab];
   [root addSubview:pane.view];pane.view.translatesAutoresizingMaskIntoConstraints=NO;[views addObject:pane.view];
   [NSLayoutConstraint activateConstraints:@[[pane.view.leadingAnchor constraintEqualToAnchor:root.leadingAnchor constant:SETTINGS_RAIL],[pane.view.topAnchor constraintEqualToAnchor:root.topAnchor],[pane.view.widthAnchor constraintEqualToConstant:SETTINGS_WIDTH]]];
  }
  NSStackView *rail=[NSStackView stackViewWithViews:tabs];
  rail.orientation=NSUserInterfaceLayoutOrientationVertical;rail.spacing=2;
  [root addSubview:rail];rail.translatesAutoresizingMaskIntoConstraints=NO;
  [NSLayoutConstraint activateConstraints:@[[rail.leadingAnchor constraintEqualToAnchor:root.leadingAnchor constant:10],[rail.topAnchor constraintEqualToAnchor:root.topAnchor constant:38]]];
  self.settingsTabs=tabs;self.settingsPanes=views;
  [self selectPane:tabs[0]];
  [window center];
  self.settingsWindow=window;
 }
 [self refreshCaptureSummary];
 [self.settingsWindow makeKeyAndOrderFront:nil];
}

#pragma mark - Updates

- (NSString *)updateFeed {
 id feed=NSBundle.mainBundle.infoDictionary[@"SUFeedURL"];
 return [feed isKindOfClass:NSString.class]?feed:nil;
}
/* Sparkle's automatic mode downloads silently and then waits for the app to
 * quit, which a capture window left open rarely does, so "install
 * automatically" looked like it did nothing. Install now and relaunch, unless
 * a recording is running; then it still waits for quit. */
- (BOOL)updater:(SPUUpdater *)updater willInstallUpdateOnQuit:(SUAppcastItem *)item immediateInstallationBlock:(void (^)(void))install {
 (void)updater;(void)item;
 if(atomic_load(&recording)) return NO;
 install();return YES;
}
- (void)checkForUpdates:(id)sender {
 if([self updateFeed].length) { [self.updater checkForUpdates:sender];return; }
 // No dead menu item: say why nothing happens rather than failing silently.
 NSAlert *alert=[[NSAlert alloc] init];
 alert.messageText=@"This build has no update feed";
 alert.informativeText=@"It was built from source rather than installed from a release, so there is nowhere to check. Run make bundle to rebuild it, and the window will offer to relaunch.";
 [alert addButtonWithTitle:@"OK"];
 [alert beginSheetModalForWindow:self.window completionHandler:nil];
}
- (NSString *)versionOnDisk {
 NSDictionary *plist=[NSDictionary dictionaryWithContentsOfURL:[NSBundle.mainBundle.bundleURL URLByAppendingPathComponent:@"Contents/Info.plist"]];
 id version=plist[@"CFBundleVersion"];
 return [version isKindOfClass:NSString.class]?version:nil;
}
- (void)checkForUpdate {
 NSString *onDisk=[self versionOnDisk];
 BOOL newer=onDisk && self.launchVersion && ![onDisk isEqualToString:self.launchVersion];
 if(newer) self.updateLabel.stringValue=[NSString stringWithFormat:@"Version %@ is installed. This window is still running %@.",onDisk,self.launchVersion];
 self.updateBar.hidden=!newer;
}
- (BOOL)obsIsRunning { return [NSRunningApplication runningApplicationsWithBundleIdentifier:@"com.obsproject.obs-studio"].count>0; }
/* Quitting is the only way a running binary picks up a new one, for this app and
 * for the OBS plugin alike, so the relaunch is handed to a detached shell that
 * outlives both of us. The bundle path reaches the shell as $1, never as script
 * text: a folder name holding a quote, $(...) or a backtick stays a name. */
- (void)relaunchApps:(BOOL)withOBS {
 NSString *script=withOBS?@"sleep 2; /usr/bin/open -b com.obsproject.obs-studio; sleep 1; exec /usr/bin/open \"$1\""
                         :@"sleep 2; exec /usr/bin/open \"$1\"";
 NSTask *task=[[NSTask alloc] init];
 task.executableURL=[NSURL fileURLWithPath:@"/bin/sh"];task.arguments=@[@"-c",script,@"sh",NSBundle.mainBundle.bundlePath];
 NSError *error=nil;
 if(![task launchAndReturnError:&error]) { [self showNote:[NSString stringWithFormat:@"Could not relaunch: %@",error.localizedDescription] error:YES];return; }
 if(withOBS) for(NSRunningApplication *obs in [NSRunningApplication runningApplicationsWithBundleIdentifier:@"com.obsproject.obs-studio"]) [obs terminate];
 [NSApp terminate:nil];
}
- (void)relaunchForUpdate:(id)sender {
 (void)sender;
 NSAlert *alert=[[NSAlert alloc] init];
 alert.messageText=@"Relaunch to use the installed version?";
 if(atomic_load(&recording)) alert.informativeText=@"The recording in progress will be finished and saved first.";
 if([self obsIsRunning]) {
  alert.informativeText=[NSString stringWithFormat:@"%@OBS is running. Its copy of the source keeps the old code until OBS itself restarts, and quitting OBS stops anything it is streaming or recording.",
   atomic_load(&recording)?@"The recording in progress will be finished and saved first. ":@""];
  [alert addButtonWithTitle:@"Relaunch This App"];
  [alert addButtonWithTitle:@"Cancel"];
  [alert addButtonWithTitle:@"Quit OBS and Relaunch Both"];
 } else {
  [alert addButtonWithTitle:@"Relaunch"];
  [alert addButtonWithTitle:@"Cancel"];
 }
 [alert beginSheetModalForWindow:self.window completionHandler:^(NSModalResponse response) {
  if(response==NSAlertSecondButtonReturn) return;
  BOOL withOBS=response==NSAlertThirdButtonReturn;
  if(atomic_load(&self->recording)) [self stopRecording:nil completion:^{ [self relaunchApps:withOBS]; }];
  else [self relaunchApps:withOBS];
 }];
}

#pragma mark - Overlay auto-hide

- (BOOL)isFullScreen { return (self.window.styleMask&NSWindowStyleMaskFullScreen)!=0; }
- (BOOL)overlayPinned { return [NSUserDefaults.standardUserDefaults boolForKey:@"overlayAlwaysVisible"]; }
- (void)showOverlay {
 self.lastPointer=[NSDate date];
 if(self.overlay.hidden) { self.overlay.hidden=NO;self.overlay.alphaValue=0; }
 [NSAnimationContext runAnimationGroup:^(NSAnimationContext *context) { context.duration=.15;self.overlay.animator.alphaValue=1; }];
}
- (void)hideOverlay {
 if(self.overlay.hidden || self.overlay.alphaValue==0) return;
 [NSAnimationContext runAnimationGroup:^(NSAnimationContext *context) { context.duration=.35;self.overlay.animator.alphaValue=0; }
  completionHandler:^{ if(self.overlay.alphaValue==0) self.overlay.hidden=YES; }];
 [NSCursor setHiddenUntilMouseMoves:YES];
}
- (void)mouseMoved:(NSEvent *)event { (void)event;[self showOverlay]; }
- (void)mouseEntered:(NSEvent *)event { (void)event;[self showOverlay]; }
- (void)mouseExited:(NSEvent *)event { (void)event;if([self isFullScreen])self.lastPointer=[NSDate dateWithTimeIntervalSinceNow:-OVERLAY_IDLE]; }

#pragma mark - Timers

- (void)showNote:(NSString *)text error:(BOOL)error {
 self.note=text;self.noteIsError=error;self.noteUntil=[NSDate dateWithTimeIntervalSinceNow:6];
 [self updateModeLine];
}
- (void)updateModeLine {
 BOOL noteLives=self.note && self.noteUntil && self.noteUntil.timeIntervalSinceNow>0;
 self.mode.stringValue=noteLives?self.note:(self.statusHint?:cardLine());
 self.mode.textColor=noteLives&&self.noteIsError?hex(HD_RED):hex(HD_MUTE);
}
- (void)tick:(NSTimer *)timer {
 (void)timer;[self updateModeLine];[self refreshCaptureSummary];
 if(++self.updateTicks%20==0) [self checkForUpdate];
 [CATransaction begin];[CATransaction setDisableActions:YES];[self layoutPicture];[CATransaction commit];
 if(!self.placeholder.hidden && self.statusKey && self.shownTitle) {
  NSArray *parts=[self.statusKey componentsSeparatedByString:@"|"];
  NSSize p=self.preview.bounds.size;CGFloat b=self.window.backingScaleFactor>0?self.window.backingScaleFactor:2;
  if(parts.count==4 && ((unsigned)lround(fmin(p.width*b,4096))!=(unsigned)[parts[2] intValue] || (unsigned)lround(fmin(p.height*b,2160))!=(unsigned)[parts[3] intValue])) {
   self.statusKey=nil;[self showStatus:self.shownStatus title:self.shownTitle detail:self.shownDetail];
  }
 }
 NSString *slow=self.paused?nil:slowLinkDetail();
 if(!self.paused && hd_device_product()==0) [self displayStatus:HD_DISCONNECTED detail:@"Connect your HD60 S using a USB 3 cable. It will start automatically."];
 else if(slow) [self displayStatus:HD_ERROR detail:slow];
 else if(self.lastFrame && -self.lastFrame.timeIntervalSinceNow>2 && self.placeholder.hidden) [self displayStatus:HD_INITIALIZING detail:@"Waiting for fresh video. Checking the HDMI signal…"];
}
- (void)meterTick:(NSTimer *)timer {
 (void)timer;
 float peak=atomic_exchange(&meterPeak,0.0f);
 // Instant attack, ~1.5 s visual decay, so brief transients stay readable.
 self.meterLevel=peak>self.meterLevel?peak:fmaxf(0,self.meterLevel-.035f);
 self.meter.doubleValue=self.meterLevel;self.settingsMeter.doubleValue=self.meterLevel;
 if(atomic_load(&recording) && self.recordingStart) {
  NSString *text=elapsedText(-self.recordingStart.timeIntervalSinceNow);
  if(![self.elapsed.stringValue isEqualToString:text]) self.elapsed.stringValue=text;
 }
 if(self.settingsWindow.isVisible) self.peakReadout.stringValue=self.meterLevel>0.0002?[NSString stringWithFormat:@"Peak: %.1f dBFS",20*log10f(self.meterLevel)]:@"Peak: none";
 // Auto-hide the control bar only in full screen; windowed keeps it visible.
 if([self isFullScreen] && !self.settingsWindow.isVisible && !self.overlayPinned && self.lastPointer && -self.lastPointer.timeIntervalSinceNow>OVERLAY_IDLE) [self hideOverlay];
}

#pragma mark - Status

- (void)showStatus:(hd_status)status title:(NSString *)title detail:(NSString *)detail {
 NSSize points=self.preview.bounds.size;
 if(points.width<160 || points.height<120) return;
 CGFloat backing=self.window.backingScaleFactor>0?self.window.backingScaleFactor:2;
 unsigned w=(unsigned)lround(fmin(points.width*backing,4096)),h=(unsigned)lround(fmin(points.height*backing,2160));
 NSString *key=[NSString stringWithFormat:@"%d|%@|%u|%u",(int)status,title,w,h];
 if([key isEqualToString:self.statusKey]) return;
 self.shownStatus=status;self.shownTitle=title;self.shownDetail=detail;
 uint8_t *bytes=status==HD_ERROR && hd_slow_link()?hd_slow_link_frame(w,h):hd_status_frame_text(w,h,status,title.UTF8String,detail.UTF8String);
 if(!bytes) return;
 CGColorSpaceRef rgb=CGColorSpaceCreateDeviceRGB();
 CGContextRef cg=CGBitmapContextCreate(bytes,w,h,8,w*4,rgb,kCGImageAlphaPremultipliedFirst|kCGBitmapByteOrder32Little);
 CGImageRef image=cg?CGBitmapContextCreateImage(cg):NULL;
 if(cg)CGContextRelease(cg);
 CGColorSpaceRelease(rgb);free(bytes);
 if(!image) return;
 self.placeholder.image=[[NSImage alloc] initWithCGImage:image size:points];
 CGImageRelease(image);self.statusKey=key;
}
- (void)displayStatus:(hd_status)value detail:(NSString *)detail {
 if(self.paused || self.closing) return;
 if(value==HD_LIVE) return; // Only a delivered frame removes the placeholder.
 self.picture.contents=nil;self.placeholder.hidden=NO;self.lastFrame=nil;
 BOOL slow=value==HD_ERROR && hd_slow_link();
 NSArray *titles=@[@"Connect your HD60 S",@"Starting up",@"Waiting for a picture",@"Live",@"Card already in use",slow?@"Plugged in at USB 2.0 speed":@"Capture stopped"];
 [self showStatus:value title:titles[value] detail:value==HD_DISCONNECTED?nil:detail];
 NSString *badgeText=slow?@"Link too slow":value==HD_NO_SIGNAL?@"No signal":value==HD_DISCONNECTED?@"Not connected":value==HD_BUSY?@"In use":value==HD_ERROR?@"Stopped":@"Connecting";
 [self setBadge:badgeText tint:value==HD_ERROR&&!slow?hex(HD_RED):value==HD_INITIALIZING?hex(HD_MUTE):hex(HD_AMBER)];
 [self setRecordAvailable:NO];
 self.chips.hidden=YES;
 self.statusHint=cardLine();
 [self updateModeLine];
 pthread_mutex_lock(&audioLock);audioCount=0;audioRead=audioWrite=0;pthread_mutex_unlock(&audioLock);
}

#pragma mark - Capture control

- (void)startCapture { atomic_store(&stop,false);atomic_fetch_add(&session,1);workerStarted=pthread_create(&worker,NULL,captureWorker,(__bridge void *)self)==0; }
- (void)stopCapture { atomic_store(&stop,true);atomic_fetch_add(&session,1);if(workerStarted) { pthread_join(worker,NULL);workerStarted=NO; } }
- (BOOL)validateMenuItem:(NSMenuItem *)item {
 if(item.action==@selector(toggleRecording:)) item.title=atomic_load(&recording)?@"Stop Recording":@"Start Recording";
 else if(item.action==@selector(toggleCapture:)) item.title=self.paused?@"Resume Capture":@"Pause Capture";
 return YES;
}
- (void)toggleCapture:(id)sender {
 (void)sender;
 if(atomic_load(&recording)) [self stopRecording:@"capture was paused" completion:nil];
 if(self.paused) {
  self.paused=NO;setSymbol(self.pauseButton,@"pause.fill",@"Pause capture");
  [self displayStatus:HD_INITIALIZING detail:@"Preparing your capture card…"];[self startCapture];
 } else {
  self.paused=YES;setSymbol(self.pauseButton,@"play.fill",@"Resume capture");[self stopCapture];
  self.picture.contents=nil;self.placeholder.hidden=NO;
  // The card really is released while paused, so the chain shows idle, not held.
  [self showStatus:HD_INITIALIZING title:@"Capture paused" detail:@"Resume to preview here. OBS and other apps keep receiving video and audio."];
  [self setBadge:@"Paused" tint:hex(HD_MUTE)];[self setRecordAvailable:NO];self.chips.hidden=YES;
  pthread_mutex_lock(&audioLock);audioCount=0;pthread_mutex_unlock(&audioLock);
 }
}
- (void)toggleFullScreen:(id)sender { (void)sender;[self.window toggleFullScreen:nil]; }
/* The window is the user's: its size never follows the input, and layoutPicture
 * fits the picture inside whatever shape it has. */
- (void)fillScreen:(id)sender { (void)sender;if(![self isFullScreen]) [self.window zoom:nil]; }
- (void)windowDidResize:(NSNotification *)notification { (void)notification;[self layoutPicture]; }
- (void)windowDidEnterFullScreen:(NSNotification *)notification {
 (void)notification;
 self.topStrip.hidden=YES;self.previewTop.constant=0;
 setSymbol(self.fullScreenButton,@"arrow.down.right.and.arrow.up.left",@"Exit full screen");
 [self showOverlay];
}
- (void)windowDidExitFullScreen:(NSNotification *)notification {
 (void)notification;
 self.topStrip.hidden=NO;self.previewTop.constant=self.stripHeight;
 [self layoutPicture];
 setSymbol(self.fullScreenButton,@"arrow.up.left.and.arrow.down.right",@"Full screen");
 [self showOverlay];
}
- (void)cancelOperation:(id)sender { (void)sender;if([self isFullScreen])[self.window toggleFullScreen:nil]; }
- (void)toggleAudio:(id)sender {
 (void)sender;
 bool on=!atomic_load(&monitor);atomic_store(&monitor,on);
 [[NSUserDefaults standardUserDefaults] setBool:on forKey:@"playCaptureAudio"];
 setSymbol(self.audioButton,on?@"speaker.wave.2.fill":@"speaker.slash.fill",on?@"Mute playback":@"Play capture audio");
 pthread_mutex_lock(&audioLock);audioCount=0;audioRead=audioWrite=0;pthread_mutex_unlock(&audioLock);
}

#pragma mark - Audio

- (void)pushAudio:(const uint8_t *)data bytes:(size_t)bytes rate:(unsigned)rate timestamp:(uint64_t)timestamp {
 if(bytes>4096 || bytes%4 || rate<8000) return;
 // Always process so the level meter works with monitoring switched off. Mute is applied
 // to playback only, below: it silences monitoring, not the recording.
 float output[2048];
 size_t samples=bytes/2;
 hd_audio_process(&audioState,data,output,samples,atomic_load(&gainCentiBel)/100.0,0,atomic_load(&limiterOn),rate);
 float previous=atomic_load(&meterPeak);
 if(audioState.peak>previous) atomic_store(&meterPeak,audioState.peak);
 int16_t pcm[2048];
 for(size_t i=0;i<samples;i++) pcm[i]=(int16_t)lrintf(fmaxf(-1,fminf(1,output[i]))*32767);
 if(atomic_load(&recording)) [self recordAudio:(const uint8_t *)pcm bytes:bytes rate:rate timestamp:timestamp];
 if(!atomic_load(&monitor)) {
  if(audioQueue) { AudioQueueDispose(audioQueue,true);audioQueue=NULL;audioRate=0; }
  return;
 }
 if(audioRate!=rate) {
  if(audioQueue) { AudioQueueDispose(audioQueue,true);audioQueue=NULL; }
  audioRate=rate;AudioStreamBasicDescription format={.mSampleRate=rate,.mFormatID=kAudioFormatLinearPCM,.mFormatFlags=kAudioFormatFlagIsSignedInteger|kAudioFormatFlagIsPacked,.mBytesPerPacket=4,.mFramesPerPacket=1,.mBytesPerFrame=4,.mChannelsPerFrame=2,.mBitsPerChannel=16};
  OSStatus created=AudioQueueNewOutput(&format,audioFill,(__bridge void *)self,NULL,NULL,0,&audioQueue);
  if(created) { audioQueue=NULL;audioRate=0;dispatch_async(dispatch_get_main_queue(),^{ self.audioButton.toolTip=[NSString stringWithFormat:@"Audio unavailable (%d)",(int)created]; });return; }
  for(int i=0;i<3;i++) { AudioQueueBufferRef buffer=NULL;if(!AudioQueueAllocateBuffer(audioQueue,rate/100*4,&buffer)) { memset(buffer->mAudioData,0,buffer->mAudioDataBytesCapacity);buffer->mAudioDataByteSize=buffer->mAudioDataBytesCapacity;AudioQueueEnqueueBuffer(audioQueue,buffer,0,NULL); } }
  OSStatus started=AudioQueueStart(audioQueue,NULL);
  if(started) { AudioQueueDispose(audioQueue,true);audioQueue=NULL;audioRate=0; }
  dispatch_async(dispatch_get_main_queue(),^{ self.audioButton.toolTip=started?[NSString stringWithFormat:@"Audio unavailable (%d)",(int)started]:@"Mute playback"; });
  if(started) return;
 }
 BOOL silent=atomic_load(&muted);
 pthread_mutex_lock(&audioLock);
 // Bound monitoring latency to 100 ms; discard stale audio after an output stall.
 if(audioCount+bytes>rate/10*4) { audioCount=0;audioRead=audioWrite=0; }
 for(size_t i=0;i<samples;i++) {
  uint16_t raw=silent?0:(uint16_t)pcm[i];
  audioRing[audioWrite]=raw&255;audioWrite=(audioWrite+1)%AUDIO_CAPACITY;
  audioRing[audioWrite]=raw>>8;audioWrite=(audioWrite+1)%AUDIO_CAPACITY;audioCount+=2;
 }
 pthread_mutex_unlock(&audioLock);
}

#pragma mark - Recording

static NSString *elapsedText(NSTimeInterval seconds) {
 int total=(int)seconds;
 return total>=3600?[NSString stringWithFormat:@"%d:%02d:%02d",total/3600,total/60%60,total%60]
                   :[NSString stringWithFormat:@"%02d:%02d",total/60,total%60];
}
- (void)recordingFailed:(NSString *)why {
 [self showNote:[NSString stringWithFormat:@"Recording failed: %@",why] error:YES];
}
- (NSURL *)recordingsFolder {
 NSURL *chosen=[NSUserDefaults.standardUserDefaults URLForKey:@"recordingFolder"];
 if(chosen) return chosen;
 NSURL *movies=[NSFileManager.defaultManager URLsForDirectory:NSMoviesDirectory inDomains:NSUserDomainMask].firstObject;
 return [movies URLByAppendingPathComponent:@"HD60 S Capture"];
}
- (void)startRecording {
 if(!haveLiveMode || self.paused) { [self recordingFailed:@"needs a live signal"];return; }
 hd_mode mode=self->liveMode;
 NSError *error=nil;
 NSURL *folder=[self recordingsFolder];
 if(![NSFileManager.defaultManager createDirectoryAtURL:folder withIntermediateDirectories:YES attributes:nil error:&error]) { [self recordingFailed:error.localizedDescription];return; }
 NSDateFormatter *stamp=[NSDateFormatter new];stamp.dateFormat=@"yyyy-MM-dd HH-mm-ss";stamp.locale=[NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
 NSURL *url=[folder URLByAppendingPathComponent:[NSString stringWithFormat:@"HD60 S %@.mov",[stamp stringFromDate:NSDate.date]]];
 AVAssetWriter *writer=[AVAssetWriter assetWriterWithURL:url fileType:AVFileTypeQuickTimeMovie error:&error];
 if(!writer) { [self recordingFailed:error.localizedDescription];return; }

 double fps=mode.rate/(mode.fractional?1.001:1);if(fps<1||fps>240)fps=60;
 double perPixel=[NSUserDefaults.standardUserDefaults integerForKey:@"recordQuality"]?.38:.2;
 NSInteger bitrate=(NSInteger)fmin(90e6,fmax(4e6,(double)mode.width*mode.height*fps*perPixel));
 NSDictionary *color=@{AVVideoColorPrimariesKey:mode.bt709?AVVideoColorPrimaries_ITU_R_709_2:AVVideoColorPrimaries_SMPTE_C,
  AVVideoTransferFunctionKey:AVVideoTransferFunction_ITU_R_709_2,
  AVVideoYCbCrMatrixKey:mode.bt709?AVVideoYCbCrMatrix_ITU_R_709_2:AVVideoYCbCrMatrix_ITU_R_601_4};
 AVAssetWriterInput *video=[AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeVideo outputSettings:@{
  AVVideoCodecKey:AVVideoCodecTypeH264,AVVideoWidthKey:@(mode.width),AVVideoHeightKey:@(mode.height),
  AVVideoColorPropertiesKey:color,
  AVVideoCompressionPropertiesKey:@{AVVideoAverageBitRateKey:@(bitrate),AVVideoExpectedSourceFrameRateKey:@((int)lround(fps)),
   AVVideoMaxKeyFrameIntervalKey:@((int)lround(fps*2)),AVVideoProfileLevelKey:AVVideoProfileLevelH264HighAutoLevel}}];
 video.expectsMediaDataInRealTime=YES;
 AVAssetWriterInputPixelBufferAdaptor *adaptor=[AVAssetWriterInputPixelBufferAdaptor assetWriterInputPixelBufferAdaptorWithAssetWriterInput:video sourcePixelBufferAttributes:@{
  (id)kCVPixelBufferPixelFormatTypeKey:@(kCVPixelFormatType_422YpCbCr8_yuvs),(id)kCVPixelBufferWidthKey:@(mode.width),(id)kCVPixelBufferHeightKey:@(mode.height)}];
 unsigned rate=mode.audio_rate>=8000?mode.audio_rate:48000;
 AVAssetWriterInput *audio=[AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeAudio outputSettings:@{
  AVFormatIDKey:@(kAudioFormatMPEG4AAC),AVNumberOfChannelsKey:@2,AVSampleRateKey:@(rate),AVEncoderBitRateKey:@192000}];
 audio.expectsMediaDataInRealTime=YES;
 if(![writer canAddInput:video] || ![writer canAddInput:audio]) { [self recordingFailed:@"unsupported input format"];return; }
 [writer addInput:video];[writer addInput:audio];
 if(![writer startWriting]) { [self recordingFailed:writer.error.localizedDescription?:@"could not start writing"];return; }

 AudioStreamBasicDescription asbd={.mSampleRate=rate,.mFormatID=kAudioFormatLinearPCM,
  .mFormatFlags=kAudioFormatFlagIsSignedInteger|kAudioFormatFlagIsPacked,.mBytesPerPacket=4,
  .mFramesPerPacket=1,.mBytesPerFrame=4,.mChannelsPerFrame=2,.mBitsPerChannel=16};
 CMAudioFormatDescriptionRef format=NULL;
 if(CMAudioFormatDescriptionCreate(NULL,&asbd,0,NULL,0,NULL,NULL,&format)) { [writer cancelWriting];[self recordingFailed:@"audio format description"];return; }

 pthread_mutex_lock(&writerLock);
 self.writer=writer;self.videoInput=video;self.audioInput=audio;self.adaptor=adaptor;
 if(recordAudioFormat)CFRelease(recordAudioFormat);
 recordAudioFormat=format;recordMode=mode;recordEpoch=0;recordSessionStarted=NO;
 pthread_mutex_unlock(&writerLock);

 self.recordingURL=url;self.recordingStart=[NSDate date];
 atomic_store(&recording,true);
 setSymbol(self.recordButton,@"stop.fill",@"Stop recording");
 self.recordGroup.layer.backgroundColor=hex(HD_REC).CGColor;
 self.elapsed.stringValue=@"00:00";[self setRecordAvailable:YES];
 [self setBadge:@"Recording" tint:hex(HD_RED)];
 [self showNote:[NSString stringWithFormat:@"Recording to %@",url.lastPathComponent] error:NO];
}
- (void)stopRecording:(NSString *)reason completion:(void (^)(void))done {
 if(!atomic_load(&recording)) { if(done)done();return; }
 atomic_store(&recording,false);
 pthread_mutex_lock(&writerLock);
 AVAssetWriter *writer=self.writer;AVAssetWriterInput *video=self.videoInput,*audio=self.audioInput;
 BOOL started=recordSessionStarted;
 self.writer=nil;self.videoInput=nil;self.audioInput=nil;self.adaptor=nil;
 if(recordAudioFormat) { CFRelease(recordAudioFormat);recordAudioFormat=NULL; }
 pthread_mutex_unlock(&writerLock);

 NSURL *url=self.recordingURL;
 setSymbol(self.recordButton,@"circle.fill",@"Record");
 self.recordGroup.layer.backgroundColor=hex(HD_PLATE_UP).CGColor;
 self.elapsed.stringValue=@"Record";[self setRecordAvailable:self.lastFrame!=nil];
 if(!writer || writer.status!=AVAssetWriterStatusWriting || !started) {
  [writer cancelWriting];
  if(!self.closing) [self recordingFailed:reason?:@"no frames were written"];
  if(done)done();return;
 }
 [video markAsFinished];[audio markAsFinished];
 [writer finishWritingWithCompletionHandler:^{
  dispatch_async(dispatch_get_main_queue(),^{
   if(!self.closing) {
    if(writer.status==AVAssetWriterStatusCompleted) [self showNote:[NSString stringWithFormat:@"Saved %@",url.lastPathComponent] error:NO];
    else [self recordingFailed:writer.error.localizedDescription?:@"write did not complete"];
   }
   if(done)done();
  });
 }];
}
- (void)toggleRecording:(id)sender {
 (void)sender;
 if(atomic_load(&recording)) [self stopRecording:nil completion:nil];
 else [self startRecording];
}
- (void)showRecordings:(id)sender {
 (void)sender;NSURL *folder=[self recordingsFolder];
 [NSFileManager.defaultManager createDirectoryAtURL:folder withIntermediateDirectories:YES attributes:nil error:nil];
 [NSWorkspace.sharedWorkspace openURL:folder];
}
- (void)recordVideo:(CVPixelBufferRef)pixel timestamp:(uint64_t)timestamp mode:(const hd_mode *)mode {
 BOOL geometryChanged=NO;
 pthread_mutex_lock(&writerLock);
 if(self.writer.status==AVAssetWriterStatusWriting) {
  if(mode->width!=recordMode.width || mode->height!=recordMode.height) geometryChanged=YES;
  else {
   if(!recordSessionStarted) { recordEpoch=timestamp;[self.writer startSessionAtSourceTime:kCMTimeZero];recordSessionStarted=YES; }
   if(timestamp>=recordEpoch && self.videoInput.readyForMoreMediaData)
    [self.adaptor appendPixelBuffer:pixel withPresentationTime:CMTimeMake((int64_t)(timestamp-recordEpoch),1000000000)];
  }
 }
 pthread_mutex_unlock(&writerLock);
 if(geometryChanged) dispatch_async(dispatch_get_main_queue(),^{ [self stopRecording:@"the input resolution changed" completion:nil]; });
}
- (void)recordAudio:(const uint8_t *)pcm bytes:(size_t)bytes rate:(unsigned)rate timestamp:(uint64_t)timestamp {
 pthread_mutex_lock(&writerLock);
 // Audio before the first video frame has no session to land in; drop it.
 if(self.writer.status==AVAssetWriterStatusWriting && recordSessionStarted && recordAudioFormat
    && timestamp>=recordEpoch && rate==recordMode.audio_rate && self.audioInput.readyForMoreMediaData) {
  CMBlockBufferRef block=NULL;
  if(!CMBlockBufferCreateWithMemoryBlock(NULL,NULL,bytes,kCFAllocatorDefault,NULL,0,bytes,kCMBlockBufferAssureMemoryNowFlag,&block)
     && !CMBlockBufferReplaceDataBytes(pcm,block,0,bytes)) {
   CMSampleBufferRef sample=NULL;
   if(!CMAudioSampleBufferCreateReadyWithPacketDescriptions(NULL,block,recordAudioFormat,(CMItemCount)(bytes/4),
        CMTimeMake((int64_t)(timestamp-recordEpoch),1000000000),NULL,&sample)) {
    [self.audioInput appendSampleBuffer:sample];CFRelease(sample);
   }
  }
  if(block)CFRelease(block);
 }
 pthread_mutex_unlock(&writerLock);
}

#pragma mark - Lifecycle

- (BOOL)applicationShouldTerminateAfterLastWindowClosed:(NSApplication *)sender { (void)sender;return YES; }
- (NSApplicationTerminateReply)applicationShouldTerminate:(NSApplication *)sender {
 (void)sender;[self.watchdog invalidate];[self.meterTimer invalidate];
 if(atomic_load(&recording)) {
  // Finish the movie before exiting, otherwise the file is left unplayable.
  [self stopRecording:nil completion:^{
   self.closing=YES;[self stopCapture];
   if(self->audioQueue) { AudioQueueDispose(self->audioQueue,true);self->audioQueue=NULL; }
   [NSApp replyToApplicationShouldTerminate:YES];
  }];
  return NSTerminateLater;
 }
 self.closing=YES;[self stopCapture];
 if(audioQueue) { AudioQueueDispose(audioQueue,true);audioQueue=NULL; }return NSTerminateNow;
}
@end

/* Run by the OBS source when OBS starts, so the app updates even if nobody
 * opens it: no window, no Dock icon, one silent update cycle, then exit. The
 * update is checked against the same signed feed and key as the app's own
 * Check for Updates, so this adds no new way in. */
@interface HDBackgroundUpdater : NSObject <NSApplicationDelegate,SPUUpdaterDelegate>
@property SPUUpdater *updater;
@property BOOL installing;
@end
@implementation HDBackgroundUpdater
- (void)applicationDidFinishLaunching:(NSNotification *)notification {
 (void)notification;
 NSBundle *bundle=NSBundle.mainBundle;
 id feed=bundle.infoDictionary[@"SUFeedURL"];
 // The window, if open, already runs its own updater; two at once would race.
 BOOL appOpen=NO;
 for(NSRunningApplication *other in [NSRunningApplication runningApplicationsWithBundleIdentifier:bundle.bundleIdentifier])
  if(other.processIdentifier!=getpid() && other.activationPolicy==NSApplicationActivationPolicyRegular) appOpen=YES;
 if(appOpen || ![feed isKindOfClass:NSString.class] || ![feed length]) { [NSApp terminate:nil];return; }
 SPUStandardUserDriver *driver=[[SPUStandardUserDriver alloc] initWithHostBundle:bundle delegate:nil];
 self.updater=[[SPUUpdater alloc] initWithHostBundle:bundle applicationBundle:bundle userDriver:driver delegate:self];
 NSError *error=nil;
 if(![self.updater startUpdater:&error]) { fprintf(stderr,"[HD60 S updater] %s\n",error.localizedDescription.UTF8String);[NSApp terminate:nil];return; }
 // Both settings are the user's, read and never written here: Sparkle stores
 // them in the app's defaults, so setting one would also overrule the choice
 // for the app itself. The default comes from SUAutomaticallyUpdate in the
 // Info.plist. With either off, this cycle could only wait for a person who
 // is not there, so there is nothing to do.
 if(!self.updater.automaticallyChecksForUpdates || !self.updater.automaticallyDownloadsUpdates) {
  fprintf(stderr,"[HD60 S updater] automatic updates are off; leaving it to the app\n");[NSApp terminate:nil];return;
 }
 [self.updater checkForUpdatesInBackground];
 // Nothing can be shown from here, so anything that waits on a person would
 // wait forever. Give the cycle a generous bound and leave.
 dispatch_after(dispatch_time(DISPATCH_TIME_NOW,(int64_t)(300*NSEC_PER_SEC)),dispatch_get_main_queue(),^{
  fprintf(stderr,"[HD60 S updater] gave up after 5 minutes\n");exit(0);
 });
}
- (BOOL)updater:(SPUUpdater *)updater willInstallUpdateOnQuit:(SUAppcastItem *)item immediateInstallationBlock:(void (^)(void))install {
 (void)updater;fprintf(stderr,"[HD60 S updater] installing %s\n",item.versionString.UTF8String);
 self.installing=YES;install();
 // Sparkle's installer replaces the bundle once this process has gone, and
 // nothing here would otherwise make it go.
 dispatch_after(dispatch_time(DISPATCH_TIME_NOW,(int64_t)(2*NSEC_PER_SEC)),dispatch_get_main_queue(),^{ exit(0); });
 return YES;
}
// Nothing to relaunch: the OBS source picks up the new service by itself.
- (BOOL)updaterShouldRelaunchApplication:(SPUUpdater *)updater { (void)updater;return NO; }
- (void)updater:(SPUUpdater *)updater didFinishUpdateCycleForUpdateCheck:(SPUUpdateCheck)check error:(NSError *)error {
 (void)updater;(void)check;
 if(error) fprintf(stderr,"[HD60 S updater] %s\n",error.localizedDescription.UTF8String);
 if(!self.installing) [NSApp terminate:nil];
}
- (void)updater:(SPUUpdater *)updater didAbortWithError:(NSError *)error {
 (void)updater;fprintf(stderr,"[HD60 S updater] aborted: %s\n",error.localizedDescription.UTF8String);[NSApp terminate:nil];
}
@end

int main(int argc,const char *argv[]) {
 @autoreleasepool {
  NSApplication *app=[NSApplication sharedApplication];
  BOOL background=argc>1 && !strcmp(argv[1],"--background-update");
  app.activationPolicy=background?NSApplicationActivationPolicyProhibited:NSApplicationActivationPolicyRegular;
  id delegate=background?[HDBackgroundUpdater new]:[CaptureApp new];
  app.delegate=delegate;[app run];
 }
 return 0;
}
