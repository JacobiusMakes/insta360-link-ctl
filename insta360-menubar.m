/*
 * insta360-menubar.m — macOS menu bar PTZ controller for Insta360 Link
 *
 * Reverse-engineered UVC Extension Unit controls. No Insta360 app needed.
 * Features: drag pad, custom presets, AI modes, gesture toggles, mic mute,
 *           global hotkeys, MIDI support.
 *
 * Build: clang -framework IOKit -framework CoreFoundation -framework AppKit \
 *        -framework Foundation -framework QuartzCore -framework CoreMIDI \
 *        -O2 -fobjc-arc -Wno-deprecated-declarations \
 *        -o insta360-menubar insta360-menubar.m
 *
 * XU9 Control Map (reverse-engineered):
 *   SEL 2 [byte0,byte1] — AI Mode: 00,03=off  00,10=body  01,10=head  06,10=deskview
 *   SEL 5 [byte0]       — Gestures bitmask: 0x02=tracking 0x04=zoom 0x08=whiteboard
 *   SEL 8 [byte2]       — Mic: 0x00=unmuted  0x50=muted
 */

#import <AppKit/AppKit.h>
#import <Foundation/Foundation.h>
#import <QuartzCore/QuartzCore.h>
#import <CoreMIDI/CoreMIDI.h>
#include <IOKit/IOKitLib.h>
#include <IOKit/IOCFPlugIn.h>
#include <IOKit/usb/IOUSBLib.h>

/* ─── Constants ──────────────────────────────────────────────────── */

#define VID 0x2e1a
#define PID 0x4c01
#define CAMERA_TERMINAL_ID 1
#define CT_PANTILT_ABSOLUTE 0x0D
#define CT_ZOOM_ABSOLUTE    0x0B
#define VC_INTERFACE        0
#define XU_MAIN             9

#define PAN_STEP   36000
#define TILT_STEP  36000
#define ZOOM_STEP  50
#define PAN_MIN  -522000
#define PAN_MAX   522000
#define TILT_MIN -324000
#define TILT_MAX  360000
#define ZOOM_MIN  100
#define ZOOM_MAX  400

#define PAD_W 240
#define PAD_H 100

#define GESTURE_TRACKING   0x02
#define GESTURE_ZOOM       0x04
#define GESTURE_WHITEBOARD 0x08
#define GESTURE_ALL        0x0E

#define PRESETS_DIR  @"~/.config/insta360-ptz"
#define PRESETS_FILE @"~/.config/insta360-ptz/presets.json"

/* ─── USB / UVC ──────────────────────────────────────────────────── */

static io_service_t find_device(void) {
    CFMutableDictionaryRef match = IOServiceMatching(kIOUSBDeviceClassName);
    if (!match) return 0;
    int32_t vid=VID, pid=PID;
    CFNumberRef cfVid=CFNumberCreate(NULL,kCFNumberSInt32Type,&vid);
    CFNumberRef cfPid=CFNumberCreate(NULL,kCFNumberSInt32Type,&pid);
    CFDictionarySetValue(match,CFSTR(kUSBVendorID),cfVid);
    CFDictionarySetValue(match,CFSTR(kUSBProductID),cfPid);
    CFRelease(cfVid); CFRelease(cfPid);
    io_iterator_t iter=0;
    IOServiceGetMatchingServices(kIOMainPortDefault,match,&iter);
    io_service_t svc=IOIteratorNext(iter);
    IOObjectRelease(iter); return svc;
}

static IOUSBDeviceInterface **open_usb(void) {
    io_service_t svc=find_device(); if(!svc) return NULL;
    IOCFPlugInInterface **plug=NULL; SInt32 score;
    IOCreatePlugInInterfaceForService(svc,kIOUSBDeviceUserClientTypeID,
        kIOCFPlugInInterfaceID,&plug,&score);
    IOObjectRelease(svc); if(!plug) return NULL;
    IOUSBDeviceInterface **dev=NULL;
    (*plug)->QueryInterface(plug,CFUUIDGetUUIDBytes(kIOUSBDeviceInterfaceID),(void**)&dev);
    (*plug)->Release(plug); if(!dev) return NULL;
    IOReturn rc=(*dev)->USBDeviceOpen(dev);
    if(rc) rc=(*dev)->USBDeviceOpenSeize(dev);
    if(rc){(*dev)->Release(dev); return NULL;}
    return dev;
}

static void close_usb(IOUSBDeviceInterface **dev) {
    if(dev){(*dev)->USBDeviceClose(dev);(*dev)->Release(dev);}
}

static int uvc_set(IOUSBDeviceInterface **dev,int unit,int sel,void *data,int len) {
    IOUSBDevRequest req={.bmRequestType=0x21,.bRequest=0x01,
        .wValue=(sel<<8),.wIndex=(unit<<8)|VC_INTERFACE,.wLength=len,.pData=data};
    return (*dev)->DeviceRequest(dev,&req)==kIOReturnSuccess?0:-1;
}

static int uvc_get(IOUSBDeviceInterface **dev,int unit,int sel,void *data,int len) {
    IOUSBDevRequest req={.bmRequestType=0xA1,.bRequest=0x81,
        .wValue=(sel<<8),.wIndex=(unit<<8)|VC_INTERFACE,.wLength=len,.pData=data};
    return (*dev)->DeviceRequest(dev,&req)==kIOReturnSuccess?(int)req.wLenDone:-1;
}

/* GET_LEN-aware read for XU selectors (required for reliable reads) */
static int xu_read(int sel, uint8_t *out, int maxLen) {
    IOUSBDeviceInterface **dev=open_usb(); if(!dev) return -1;
    uint8_t lenBuf[2]={0};
    IOUSBDevRequest lenReq={.bmRequestType=0xA1,.bRequest=0x85,
        .wValue=(sel<<8),.wIndex=(XU_MAIN<<8)|VC_INTERFACE,.wLength=2,.pData=lenBuf};
    (*dev)->DeviceRequest(dev,&lenReq);
    int len=lenBuf[0]|(lenBuf[1]<<8);
    if(len<=0||len>256) len=64;
    if(len>maxLen) len=maxLen;
    memset(out,0,maxLen);
    IOUSBDevRequest req={.bmRequestType=0xA1,.bRequest=0x81,
        .wValue=(sel<<8),.wIndex=(XU_MAIN<<8)|VC_INTERFACE,.wLength=len,.pData=out};
    int r=(*dev)->DeviceRequest(dev,&req)==kIOReturnSuccess?len:-1;
    close_usb(dev); return r;
}

static int xu_write(int sel, uint8_t *data, int len) {
    IOUSBDeviceInterface **dev=open_usb(); if(!dev) return -1;
    IOUSBDevRequest req={.bmRequestType=0x21,.bRequest=0x01,
        .wValue=(sel<<8),.wIndex=(XU_MAIN<<8)|VC_INTERFACE,.wLength=len,.pData=data};
    int r=(*dev)->DeviceRequest(dev,&req)==kIOReturnSuccess?0:-1;
    close_usb(dev); return r;
}

/* ─── Helpers ────────────────────────────────────────────────────── */

static inline int32_t rd32(const uint8_t *p){return p[0]|(p[1]<<8)|(p[2]<<16)|(p[3]<<24);}
static inline int16_t rd16(const uint8_t *p){return p[0]|(p[1]<<8);}
static inline void wr32(uint8_t *p,int32_t v){p[0]=v;p[1]=v>>8;p[2]=v>>16;p[3]=v>>24;}
static inline void wr16(uint8_t *p,int16_t v){p[0]=v;p[1]=v>>8;}
static int32_t cl32(int32_t v,int32_t lo,int32_t hi){return v<lo?lo:v>hi?hi:v;}
static int16_t cl16(int16_t v,int16_t lo,int16_t hi){return v<lo?lo:v>hi?hi:v;}

/* ─── PTZ Controls ───────────────────────────────────────────────── */

static void get_pantilt(IOUSBDeviceInterface **dev,int32_t *pan,int32_t *tilt) {
    uint8_t b[8]={0};
    if(uvc_get(dev,CAMERA_TERMINAL_ID,CT_PANTILT_ABSOLUTE,b,8)==8){*pan=rd32(b);*tilt=rd32(b+4);}
}
static int16_t get_zoom(IOUSBDeviceInterface **dev) {
    uint8_t b[2]={0}; return uvc_get(dev,CAMERA_TERMINAL_ID,CT_ZOOM_ABSOLUTE,b,2)==2?rd16(b):100;
}
static void set_pantilt(IOUSBDeviceInterface **dev,int32_t pan,int32_t tilt) {
    pan=cl32(pan,PAN_MIN,PAN_MAX); tilt=cl32(tilt,TILT_MIN,TILT_MAX);
    uint8_t b[8]; wr32(b,pan); wr32(b+4,tilt);
    uvc_set(dev,CAMERA_TERMINAL_ID,CT_PANTILT_ABSOLUTE,b,8);
}
static void set_zoom_val(IOUSBDeviceInterface **dev,int16_t z) {
    z=cl16(z,ZOOM_MIN,ZOOM_MAX); uint8_t b[2]; wr16(b,z);
    uvc_set(dev,CAMERA_TERMINAL_ID,CT_ZOOM_ABSOLUTE,b,2);
}
static void move_to(int32_t pan,int32_t tilt,int16_t zoom) {
    IOUSBDeviceInterface **dev=open_usb(); if(!dev) return;
    set_pantilt(dev,pan,tilt); set_zoom_val(dev,zoom); close_usb(dev);
}
static void nudge(int32_t dp,int32_t dt,int16_t dz) {
    IOUSBDeviceInterface **dev=open_usb(); if(!dev) return;
    int32_t p,t; get_pantilt(dev,&p,&t); int16_t z=get_zoom(dev);
    set_pantilt(dev,p+dp,t+dt); if(dz) set_zoom_val(dev,z+dz); close_usb(dev);
}

/* Forward declarations */
static void set_ai_mode(int idx);

/* ─── Camera Power Control ───────────────────────────────────────── */

static void camera_reset(void) {
    IOUSBDeviceInterface **dev=open_usb(); if(!dev) return;
    /* Re-enumerate = full firmware reboot. Camera will wake with gimbal active. */
    (*dev)->USBDeviceReEnumerate(dev, 0);
    (*dev)->Release(dev); /* Don't close — device is disconnecting */
    /* Wait for device to re-appear */
    for(int i=0;i<10;i++){
        sleep(1);
        io_service_t s=find_device();
        if(s){IOObjectRelease(s);break;}
    }
    /* Restart coreaudiod to prevent deadlock */
    sleep(1);
    system("killall coreaudiod 2>/dev/null");
    sleep(1);
    /* Immediately send PTZ + AI mode commands to keep camera engaged */
    move_to(0, 0, 100);
    set_ai_mode(1); /* body tracking */
    uint8_t g=GESTURE_ALL; uint8_t gb[64]={0}; gb[0]=g;
    xu_write(5,gb,64);
}

/* ─── AI Mode Control (XU9 SEL2) ────────────────────────────────── */

typedef struct { const char *name; uint8_t b0,b1; } AIMode;
static AIMode aiModes[] = {
    {"AI Off",       0x00, 0x03},
    {"Body Track",   0x00, 0x10},
    {"Head Track",   0x01, 0x10},
    {"DeskView",     0x06, 0x10},
    {NULL,0,0}
};

static int get_ai_mode(void) {
    uint8_t buf[64]; if(xu_read(2,buf,64)<0) return -1;
    for(int i=0; aiModes[i].name; i++)
        if(buf[0]==aiModes[i].b0 && buf[1]==aiModes[i].b1) return i;
    return -1;
}

static void set_ai_mode(int idx) {
    if(idx<0 || !aiModes[idx].name) return;
    uint8_t buf[64]={0}; buf[0]=aiModes[idx].b0; buf[1]=aiModes[idx].b1;
    xu_write(2,buf,52);
}

/* ─── Gesture Control (XU9 SEL5 bitmask) ─────────────────────────── */

static uint8_t gesture_read(void) {
    uint8_t buf[64]; return xu_read(5,buf,64)>0 ? buf[0] : 0;
}
static void gesture_write(uint8_t val) {
    uint8_t buf[64]={0}; buf[0]=val; xu_write(5,buf,64);
}

/* ─── Mic Mute (XU9 SEL8 byte2) ─────────────────────────────────── */

static BOOL mic_is_muted(void) {
    uint8_t buf[64]; return xu_read(8,buf,64)>0 && buf[2]!=0;
}
static void mic_set_mute(BOOL mute) {
    uint8_t buf[64]; if(xu_read(8,buf,64)<0) return;
    buf[2] = mute ? 0x50 : 0x00;
    xu_write(8,buf,64);
}

/* ─── Preset Storage ─────────────────────────────────────────────── */

typedef struct { const char *name; int32_t pan,tilt; int16_t zoom; } Preset;
static Preset defaultPresets[] = {
    {"Desk",       0,      -36000, 150},
    {"Whiteboard", 180000,  72000, 100},
    {"Wide",       0,       0,     100},
    {"Close-up",   0,      -18000, 300},
    {"Home",       0,       0,     100},
    {NULL,0,0,0}
};

@interface PresetManager : NSObject
@property (strong) NSMutableArray<NSDictionary*> *presets;
+ (instancetype)shared;
- (void)load;
- (void)save;
- (void)addPresetWithName:(NSString*)name pan:(int32_t)pan tilt:(int32_t)tilt zoom:(int16_t)zoom;
- (void)removePresetAtIndex:(NSUInteger)idx;
@end

@implementation PresetManager
+ (instancetype)shared {
    static PresetManager *s; static dispatch_once_t t;
    dispatch_once(&t, ^{ s=[[PresetManager alloc]init]; [s load]; }); return s;
}
- (void)load {
    NSString *path=[PRESETS_FILE stringByExpandingTildeInPath];
    NSData *data=[NSData dataWithContentsOfFile:path];
    if(data) self.presets=[NSJSONSerialization JSONObjectWithData:data options:NSJSONReadingMutableContainers error:nil];
    if(!self.presets){
        self.presets=[NSMutableArray array];
        for(Preset *p=defaultPresets;p->name;p++)
            [self.presets addObject:@{@"name":[NSString stringWithUTF8String:p->name],
                @"pan":@(p->pan),@"tilt":@(p->tilt),@"zoom":@(p->zoom)}];
        [self save];
    }
}
- (void)save {
    NSString *dir=[PRESETS_DIR stringByExpandingTildeInPath];
    [[NSFileManager defaultManager]createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    NSData *data=[NSJSONSerialization dataWithJSONObject:self.presets options:NSJSONWritingPrettyPrinted error:nil];
    [data writeToFile:[PRESETS_FILE stringByExpandingTildeInPath] atomically:YES];
}
- (void)addPresetWithName:(NSString*)name pan:(int32_t)pan tilt:(int32_t)tilt zoom:(int16_t)zoom {
    [self.presets addObject:@{@"name":name,@"pan":@(pan),@"tilt":@(tilt),@"zoom":@(zoom)}];
    [self save];
}
- (void)removePresetAtIndex:(NSUInteger)idx {
    if(idx<self.presets.count){[self.presets removeObjectAtIndex:idx];[self save];}
}
@end

/* ─── Drag Pad View ──────────────────────────────────────────────── */

@interface DragPadView : NSView
@property (nonatomic) NSPoint dragStart;
@property (nonatomic) int32_t startPan, startTilt;
@property (nonatomic) BOOL isDragging;
@property (nonatomic,strong) NSTextField *label;
@end

@implementation DragPadView
- (instancetype)initWithFrame:(NSRect)frame {
    self=[super initWithFrame:frame]; if(!self) return nil;
    self.wantsLayer=YES;
    self.layer.backgroundColor=[NSColor colorWithWhite:0.15 alpha:1.0].CGColor;
    self.layer.cornerRadius=8;
    self.layer.borderWidth=1;
    self.layer.borderColor=[NSColor colorWithWhite:0.3 alpha:1.0].CGColor;

    CAShapeLayer *cross=[CAShapeLayer layer];
    CGMutablePathRef path=CGPathCreateMutable();
    CGPathMoveToPoint(path,NULL,PAD_W/2,6);CGPathAddLineToPoint(path,NULL,PAD_W/2,PAD_H-6);
    CGPathMoveToPoint(path,NULL,6,PAD_H/2);CGPathAddLineToPoint(path,NULL,PAD_W-6,PAD_H/2);
    cross.path=path;cross.strokeColor=[NSColor colorWithWhite:0.3 alpha:0.5].CGColor;
    cross.lineWidth=0.5;CGPathRelease(path);[self.layer addSublayer:cross];

    CATextLayer *arrows=[CATextLayer layer];
    arrows.string=@"\u2190 \u2192 \u2191 \u2193";arrows.fontSize=18;
    arrows.foregroundColor=[NSColor colorWithWhite:0.25 alpha:1.0].CGColor;
    arrows.alignmentMode=kCAAlignmentCenter;
    arrows.frame=CGRectMake(0,PAD_H/2-14,PAD_W,28);
    [self.layer addSublayer:arrows];

    self.label=[[NSTextField alloc]initWithFrame:NSMakeRect(4,2,PAD_W-8,14)];
    self.label.editable=NO;self.label.bordered=NO;self.label.drawsBackground=NO;
    self.label.textColor=[NSColor colorWithWhite:0.55 alpha:1.0];
    self.label.font=[NSFont monospacedSystemFontOfSize:9 weight:NSFontWeightRegular];
    self.label.alignment=NSTextAlignmentCenter;
    self.label.stringValue=@"drag \u2022 scroll zoom \u2022 dblclick home";
    [self addSubview:self.label];
    return self;
}
- (void)updateLabel {
    dispatch_async(dispatch_get_global_queue(0,0), ^{
        IOUSBDeviceInterface **dev=open_usb();
        if(dev){
            int32_t p,t;get_pantilt(dev,&p,&t);int16_t z=get_zoom(dev);close_usb(dev);
            NSString *s=[NSString stringWithFormat:
                @"pan:%.0f\u00B0 tilt:%.0f\u00B0 zoom:%.1fx",p/3600.0,t/3600.0,z/100.0];
            dispatch_async(dispatch_get_main_queue(),^{self.label.stringValue=s;});
        } else {
            dispatch_async(dispatch_get_main_queue(),^{self.label.stringValue=@"camera off";});
        }
    });
}
- (void)mouseDown:(NSEvent*)e {
    self.dragStart=[self convertPoint:e.locationInWindow fromView:nil];
    self.isDragging=YES;
    IOUSBDeviceInterface **dev=open_usb();
    if(dev){get_pantilt(dev,&_startPan,&_startTilt);close_usb(dev);}
    self.layer.borderColor=[NSColor systemBlueColor].CGColor;self.layer.borderWidth=2;
}
- (void)mouseDragged:(NSEvent*)e {
    if(!self.isDragging) return;
    NSPoint c=[self convertPoint:e.locationInWindow fromView:nil];
    int32_t np=self.startPan+(int32_t)((c.x-self.dragStart.x)*2000);
    int32_t nt=self.startTilt+(int32_t)((c.y-self.dragStart.y)*2000);
    IOUSBDeviceInterface **dev=open_usb();
    if(dev){set_pantilt(dev,np,nt);close_usb(dev);
        self.label.stringValue=[NSString stringWithFormat:@"pan:%.0f\u00B0 tilt:%.0f\u00B0",
            cl32(np,PAN_MIN,PAN_MAX)/3600.0,cl32(nt,TILT_MIN,TILT_MAX)/3600.0];}
}
- (void)mouseUp:(NSEvent*)e {
    self.isDragging=NO;
    self.layer.borderColor=[NSColor colorWithWhite:0.3 alpha:1.0].CGColor;self.layer.borderWidth=1;
    [self updateLabel];
    if(e.clickCount>=2){move_to(0,0,100);
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,300*NSEC_PER_MSEC),
            dispatch_get_main_queue(),^{[self updateLabel];});}
}
- (void)scrollWheel:(NSEvent*)e {
    int16_t dz=(int16_t)(e.deltaY*-10);if(dz==0) return;
    IOUSBDeviceInterface **dev=open_usb();
    if(dev){int16_t z=get_zoom(dev);set_zoom_val(dev,z+dz);close_usb(dev);[self updateLabel];}
}
- (BOOL)acceptsFirstMouse:(NSEvent*)e{return YES;}
@end

/* ─── Controller ─────────────────────────────────────────────────── */

@interface PTZController : NSObject <NSApplicationDelegate, NSMenuDelegate>
@property (strong) NSStatusItem *statusItem;
@property (strong) DragPadView *dragPad;
@property (strong) id globalMonitor;
@property (nonatomic) MIDIClientRef midiClient;
@property (nonatomic) MIDIPortRef midiPort;
@end

@implementation PTZController

- (void)rebuildMenu {
    NSMenu *menu=[[NSMenu alloc]init];
    menu.delegate=self; menu.autoenablesItems=NO;

    /* ── Drag Pad ── */
    self.dragPad=[[DragPadView alloc]initWithFrame:NSMakeRect(0,0,PAD_W,PAD_H)];
    NSMenuItem *padItem=[[NSMenuItem alloc]init]; padItem.view=self.dragPad;
    [menu addItem:padItem];
    [menu addItem:[NSMenuItem separatorItem]];

    /* ── AI Mode ── */
    int curMode=-1;
    @try { curMode=get_ai_mode(); } @catch(id e) {}
    for(int i=0;aiModes[i].name;i++){
        /* Use attributed title for toggle items to prevent menu close */
        NSMenuItem *item=[[NSMenuItem alloc]initWithTitle:
            [NSString stringWithUTF8String:aiModes[i].name]
            action:@selector(setAIMode:) keyEquivalent:@""];
        item.tag=i; item.target=self;
        item.state=(i==curMode)?NSControlStateValueOn:NSControlStateValueOff;
        [menu addItem:item];
    }
    [menu addItem:[NSMenuItem separatorItem]];

    /* ── Gestures ── */
    uint8_t gstate=0;
    @try { gstate=gesture_read(); } @catch(id e) {}

    NSMenuItem *g1=[[NSMenuItem alloc]initWithTitle:@"Gesture: AI Track"
        action:@selector(toggleTracking:) keyEquivalent:@""];
    g1.state=(gstate&GESTURE_TRACKING)?NSControlStateValueOn:NSControlStateValueOff;
    g1.target=self;[menu addItem:g1];

    NSMenuItem *g2=[[NSMenuItem alloc]initWithTitle:@"Gesture: Zoom"
        action:@selector(toggleZoomGesture:) keyEquivalent:@""];
    g2.state=(gstate&GESTURE_ZOOM)?NSControlStateValueOn:NSControlStateValueOff;
    g2.target=self;[menu addItem:g2];

    NSMenuItem *g3=[[NSMenuItem alloc]initWithTitle:@"Gesture: Whiteboard"
        action:@selector(toggleWhiteboard:) keyEquivalent:@""];
    g3.state=(gstate&GESTURE_WHITEBOARD)?NSControlStateValueOn:NSControlStateValueOff;
    g3.target=self;[menu addItem:g3];

    [menu addItem:[NSMenuItem separatorItem]];

    /* ── Quick Modes ── */
    NSMenuItem *closeupItem=[[NSMenuItem alloc]initWithTitle:@"\U0001F50D Close-up (head track + 3.5x)"
        action:@selector(quickCloseup:) keyEquivalent:@"c"];
    closeupItem.target=self;[menu addItem:closeupItem];

    [menu addItem:[NSMenuItem separatorItem]];

    /* ── Mic ── */
    BOOL muted=NO;
    @try { muted=mic_is_muted(); } @catch(id e) {}
    NSMenuItem *micItem=[[NSMenuItem alloc]initWithTitle:muted?@"\U0001F507 Mic Muted":@"\U0001F50A Mic On"
        action:@selector(toggleMic:) keyEquivalent:@"m"];
    micItem.target=self;[menu addItem:micItem];

    [menu addItem:[NSMenuItem separatorItem]];

    /* ── Presets ── */
    NSMenuItem *ph=[[NSMenuItem alloc]initWithTitle:@"PRESETS" action:nil keyEquivalent:@""];
    ph.enabled=NO;[menu addItem:ph];

    PresetManager *pm=[PresetManager shared];
    for(NSUInteger i=0;i<pm.presets.count;i++){
        NSDictionary *p=pm.presets[i];
        NSString *key=i<9?[NSString stringWithFormat:@"%lu",(unsigned long)(i+1)]:@"";
        NSMenuItem *item=[[NSMenuItem alloc]initWithTitle:
            [NSString stringWithFormat:@"  %@",p[@"name"]]
            action:@selector(applyPreset:) keyEquivalent:key];
        item.tag=(NSInteger)i;item.target=self;[menu addItem:item];
    }
    [menu addItem:[NSMenuItem separatorItem]];

    NSMenuItem *saveItem=[[NSMenuItem alloc]initWithTitle:@"  + Save Current Position..."
        action:@selector(savePreset:) keyEquivalent:@"s"];
    saveItem.target=self;[menu addItem:saveItem];

    NSMenuItem *editItem=[[NSMenuItem alloc]initWithTitle:@"  - Delete Last Preset"
        action:@selector(deleteLastPreset:) keyEquivalent:@""];
    editItem.target=self;[menu addItem:editItem];

    NSMenuItem *resetItem=[[NSMenuItem alloc]initWithTitle:@"  Reset to Defaults"
        action:@selector(resetPresets:) keyEquivalent:@""];
    resetItem.target=self;[menu addItem:resetItem];

    [menu addItem:[NSMenuItem separatorItem]];

    /* ── Hotkeys ── */
    NSMenuItem *hh=[[NSMenuItem alloc]initWithTitle:@"HOTKEYS (\u2303\u2325+key)" action:nil keyEquivalent:@""];
    hh.enabled=NO;[menu addItem:hh];
    NSMenuItem *hk=[[NSMenuItem alloc]initWithTitle:
        @"  1-9: presets  arrows: move  +/-: zoom" action:nil keyEquivalent:@""];
    hk.enabled=NO;[menu addItem:hk];

    [menu addItem:[NSMenuItem separatorItem]];

    /* ── Camera power ── */
    NSMenuItem *resetItem2=[[NSMenuItem alloc]initWithTitle:@"\U000026A1 Reset Camera (re-enumerate)"
        action:@selector(cameraReset:) keyEquivalent:@"r"];
    resetItem2.target=self;[menu addItem:resetItem2];

    [menu addItem:[NSMenuItem separatorItem]];

    NSMenuItem *quit=[[NSMenuItem alloc]initWithTitle:@"Quit"
        action:@selector(doQuit:) keyEquivalent:@"q"];
    quit.target=self;[menu addItem:quit];

    self.statusItem.menu=menu;
}

- (void)applicationDidFinishLaunching:(NSNotification*)notification {
    self.statusItem=[[NSStatusBar systemStatusBar]statusItemWithLength:NSVariableStatusItemLength];
    self.statusItem.button.title=@"\U0001F3A5";
    self.statusItem.button.toolTip=@"Insta360 Link PTZ";
    [self rebuildMenu];
    [self setupGlobalHotkeys];
    [self setupMIDI];
}

- (void)menuWillOpen:(NSMenu*)menu {
    [self.dragPad updateLabel];
}

/* All USB actions dispatched off main thread to prevent menu freeze */
#define ASYNC(block) dispatch_async(dispatch_get_global_queue(0,0), ^{ block; })

/* ─── AI Mode ────────────────────────────────────────────────────── */

- (void)setAIMode:(NSMenuItem*)sender {
    int mode=(int)sender.tag;
    ASYNC(set_ai_mode(mode));
    /* Update checkmarks without closing menu */
    for (NSMenuItem *item in sender.menu.itemArray) {
        if (item.action == @selector(setAIMode:)) {
            item.state = (item.tag == mode) ? NSControlStateValueOn : NSControlStateValueOff;
        }
    }
}

/* ─── Gestures ───────────────────────────────────────────────────── */

- (void)toggleGestureBit:(uint8_t)bit sender:(NSMenuItem*)sender {
    sender.state = (sender.state == NSControlStateValueOn) ? NSControlStateValueOff : NSControlStateValueOn;
    uint8_t newVal = 0;
    /* Read current state from menu checkmarks (faster than USB read) */
    for (NSMenuItem *item in sender.menu.itemArray) {
        if (item.action == @selector(toggleTracking:) && item.state == NSControlStateValueOn) newVal |= GESTURE_TRACKING;
        if (item.action == @selector(toggleZoomGesture:) && item.state == NSControlStateValueOn) newVal |= GESTURE_ZOOM;
        if (item.action == @selector(toggleWhiteboard:) && item.state == NSControlStateValueOn) newVal |= GESTURE_WHITEBOARD;
    }
    ASYNC(gesture_write(newVal));
}
- (void)toggleTracking:(NSMenuItem*)s    { [self toggleGestureBit:GESTURE_TRACKING sender:s]; }
- (void)toggleZoomGesture:(NSMenuItem*)s { [self toggleGestureBit:GESTURE_ZOOM sender:s]; }
- (void)toggleWhiteboard:(NSMenuItem*)s  { [self toggleGestureBit:GESTURE_WHITEBOARD sender:s]; }

/* ─── Quick Modes ────────────────────────────────────────────────── */

- (void)quickCloseup:(id)s {
    ASYNC(
        /* Enable head tracking */
        set_ai_mode(2);
        gesture_write(GESTURE_TRACKING);
        /* Wait for tracking to settle on face */
        sleep(3);
        /* Zoom into wherever tracking locked on */
        IOUSBDeviceInterface **dev=open_usb();
        if(dev){ set_zoom_val(dev, 350); close_usb(dev); }
    );
}

/* ─── Mic ────────────────────────────────────────────────────────── */

- (void)toggleMic:(NSMenuItem*)s {
    BOOL willMute = ![s.title containsString:@"Muted"];
    s.title = willMute ? @"\U0001F507 Mic Muted" : @"\U0001F50A Mic On";
    ASYNC(mic_set_mute(willMute));
}

/* ─── Presets ────────────────────────────────────────────────────── */

- (void)applyPreset:(NSMenuItem*)sender {
    PresetManager *pm=[PresetManager shared];
    NSUInteger idx=(NSUInteger)sender.tag; if(idx>=pm.presets.count) return;
    NSDictionary *p=pm.presets[idx];
    int32_t pan=[p[@"pan"]intValue]; int32_t tilt=[p[@"tilt"]intValue]; int16_t zoom=[p[@"zoom"]shortValue];
    ASYNC(move_to(pan,tilt,zoom));
}

- (void)savePreset:(id)sender {
    IOUSBDeviceInterface **dev=open_usb(); if(!dev) return;
    int32_t pan,tilt; get_pantilt(dev,&pan,&tilt); int16_t zoom=get_zoom(dev); close_usb(dev);

    NSAlert *alert=[[NSAlert alloc]init];
    alert.messageText=@"Save Camera Preset";
    alert.informativeText=[NSString stringWithFormat:
        @"Current: pan=%.0f\u00B0 tilt=%.0f\u00B0 zoom=%.1fx",pan/3600.0,tilt/3600.0,zoom/100.0];
    [alert addButtonWithTitle:@"Save"]; [alert addButtonWithTitle:@"Cancel"];
    NSTextField *input=[[NSTextField alloc]initWithFrame:NSMakeRect(0,0,200,24)];
    input.stringValue=@"My Preset"; alert.accessoryView=input;
    if([alert runModal]==NSAlertFirstButtonReturn){
        NSString *name=input.stringValue; if(name.length==0) name=@"Untitled";
        [[PresetManager shared]addPresetWithName:name pan:pan tilt:tilt zoom:zoom];
        [self rebuildMenu];
    }
}

- (void)deleteLastPreset:(id)sender {
    PresetManager *pm=[PresetManager shared]; if(pm.presets.count==0) return;
    NSString *name=pm.presets.lastObject[@"name"];
    NSAlert *alert=[[NSAlert alloc]init];
    alert.messageText=[NSString stringWithFormat:@"Delete \"%@\"?",name];
    [alert addButtonWithTitle:@"Delete"]; [alert addButtonWithTitle:@"Cancel"];
    if([alert runModal]==NSAlertFirstButtonReturn){
        [pm removePresetAtIndex:pm.presets.count-1]; [self rebuildMenu];
    }
}

- (void)resetPresets:(id)sender {
    NSAlert *alert=[[NSAlert alloc]init];
    alert.messageText=@"Reset all presets to defaults?";
    [alert addButtonWithTitle:@"Reset"]; [alert addButtonWithTitle:@"Cancel"];
    if([alert runModal]==NSAlertFirstButtonReturn){
        PresetManager *pm=[PresetManager shared]; pm.presets=nil;
        [[NSFileManager defaultManager]removeItemAtPath:[PRESETS_FILE stringByExpandingTildeInPath] error:nil];
        [pm load]; [self rebuildMenu];
    }
}

/* ─── Global Hotkeys (Ctrl+Option) ───────────────────────────────── */

- (void)setupGlobalHotkeys {
    self.globalMonitor=[NSEvent addGlobalMonitorForEventsMatchingMask:NSEventMaskKeyDown
        handler:^(NSEvent *event) {
            NSUInteger flags=event.modifierFlags & NSEventModifierFlagDeviceIndependentFlagsMask;
            if(flags!=(NSEventModifierFlagControl|NSEventModifierFlagOption)) return;
            PresetManager *pm=[PresetManager shared];
            switch(event.keyCode){
                case 18:case 19:case 20:case 21:case 23:case 22:case 26:case 28:case 25:{
                    int map[]={18,19,20,21,23,22,26,28,25};
                    for(int i=0;i<9;i++){
                        if(event.keyCode==map[i]&&i<(int)pm.presets.count){
                            NSDictionary *p=pm.presets[i];
                            move_to([p[@"pan"]intValue],[p[@"tilt"]intValue],[p[@"zoom"]shortValue]);
                            break;
                        }
                    } break;
                }
                case 29: move_to(0,0,100); break;
                case 123: nudge(-PAN_STEP,0,0); break;
                case 124: nudge(PAN_STEP,0,0); break;
                case 126: nudge(0,TILT_STEP,0); break;
                case 125: nudge(0,-TILT_STEP,0); break;
                case 24: nudge(0,0,ZOOM_STEP); break;
                case 27: nudge(0,0,-ZOOM_STEP); break;

                /* C = close-up (head track + delayed zoom) */
                case 8: {
                    set_ai_mode(2); gesture_write(GESTURE_TRACKING);
                    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,2*NSEC_PER_SEC),
                        dispatch_get_global_queue(0,0),^{
                            IOUSBDeviceInterface**d=open_usb();
                            if(d){set_zoom_val(d,350);close_usb(d);}
                        });
                    break;
                }
            }
        }];
}

/* ─── MIDI (CC → PTZ) ────────────────────────────────────────────── */

static void midiNotify(const MIDINotification *m,void *r){}
static void midiRead(const MIDIPacketList *pl,void *r,void *s){
    const MIDIPacket *pk=&pl->packet[0];
    for(UInt32 i=0;i<pl->numPackets;i++){
        if(pk->length>=3&&(pk->data[0]&0xF0)==0xB0){
            uint8_t cc=pk->data[1],val=pk->data[2];
            switch(cc){
                case 1:{int32_t p=PAN_MIN+(int32_t)((PAN_MAX-PAN_MIN)*val/127.0);
                    IOUSBDeviceInterface **d=open_usb();if(d){int32_t op,ot;get_pantilt(d,&op,&ot);
                    set_pantilt(d,p,ot);close_usb(d);}break;}
                case 2:{int32_t t=TILT_MIN+(int32_t)((TILT_MAX-TILT_MIN)*val/127.0);
                    IOUSBDeviceInterface **d=open_usb();if(d){int32_t op,ot;get_pantilt(d,&op,&ot);
                    set_pantilt(d,op,t);close_usb(d);}break;}
                case 7:{int16_t z=ZOOM_MIN+(int16_t)((ZOOM_MAX-ZOOM_MIN)*val/127.0);
                    IOUSBDeviceInterface **d=open_usb();if(d){set_zoom_val(d,z);close_usb(d);}break;}
                case 20:case 21:case 22:case 23:case 24:{
                    if(val>0){int idx=cc-20;PresetManager *pm=[PresetManager shared];
                    if(idx<(int)pm.presets.count){NSDictionary *p=pm.presets[idx];
                    move_to([p[@"pan"]intValue],[p[@"tilt"]intValue],[p[@"zoom"]shortValue]);}}break;}
            }
        }
        pk=MIDIPacketNext(pk);
    }
}
- (void)setupMIDI {
    if(MIDIClientCreate(CFSTR("Insta360PTZ"),midiNotify,NULL,&_midiClient)!=noErr) return;
    if(MIDIInputPortCreate(_midiClient,CFSTR("In"),midiRead,NULL,&_midiPort)!=noErr) return;
    ItemCount n=MIDIGetNumberOfSources();
    for(ItemCount i=0;i<n;i++) MIDIPortConnectSource(_midiPort,MIDIGetSource(i),NULL);
}

/* ─── Camera Power ───────────────────────────────────────────────── */

- (void)cameraReset:(id)s {
    dispatch_async(dispatch_get_global_queue(0,0), ^{ camera_reset(); });
}

- (void)doQuit:(id)s {
    if(self.globalMonitor)[NSEvent removeMonitor:self.globalMonitor];
    [NSApp terminate:nil];
}
@end

/* ─── Main ────────────────────────────────────────────────────────── */

int main(int argc,char *argv[]) {
    @autoreleasepool {
        NSApplication *app=[NSApplication sharedApplication];
        app.activationPolicy=NSApplicationActivationPolicyAccessory;
        PTZController *c=[[PTZController alloc]init]; app.delegate=c;
        [app run];
    }
    return 0;
}
