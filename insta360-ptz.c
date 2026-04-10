/*
 * insta360-ptz.c — Pan/Tilt/Zoom control for Insta360 Link via UVC
 *
 * Uses standard UVC Camera Terminal controls + Insta360 Extension Units.
 * No Insta360 app required.
 *
 * Build: clang -framework IOKit -framework CoreFoundation -O2 -o insta360-ptz insta360-ptz.c
 *
 * Usage:
 *   insta360-ptz --probe              Discover control ranges
 *   insta360-ptz --get                Get current position
 *   insta360-ptz --pan 30 --tilt -15  Set absolute pan/tilt
 *   insta360-ptz --zoom 200           Set absolute zoom
 *   insta360-ptz --preset desk        Apply named preset
 *   insta360-ptz --home               Center camera (pan=0, tilt=0, zoom=min)
 */

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <mach/mach.h>
#include <IOKit/IOKitLib.h>
#include <IOKit/IOCFPlugIn.h>
#include <IOKit/usb/IOUSBLib.h>
#include <CoreFoundation/CoreFoundation.h>

#define VID 0x2e1a
#define PID 0x4c01

/* UVC Camera Terminal control selectors */
#define CT_AE_MODE           0x02
#define CT_FOCUS_ABSOLUTE    0x06
#define CT_FOCUS_AUTO        0x08
#define CT_ZOOM_ABSOLUTE     0x0B
#define CT_PANTILT_ABSOLUTE  0x0D
#define CT_PANTILT_RELATIVE  0x0E

/* UVC Processing Unit control selectors */
#define PU_BRIGHTNESS        0x02
#define PU_CONTRAST          0x03

/* UVC request types */
#define UVC_SET_CUR  0x01
#define UVC_GET_CUR  0x81
#define UVC_GET_MIN  0x82
#define UVC_GET_MAX  0x83
#define UVC_GET_RES  0x84
#define UVC_GET_LEN  0x85
#define UVC_GET_INFO 0x86
#define UVC_GET_DEF  0x87

/* Unit IDs from descriptor dump */
#define CAMERA_TERMINAL_ID  1
#define PROCESSING_UNIT_ID  5
#define XU_MAIN_ID          9   /* FAF1672D - main extension unit */

/* Video control interface */
#define VC_INTERFACE  0

/* ─── Device handling ─────────────────────────────────────────────── */

static IOUSBDeviceInterface **g_dev = NULL;

static io_service_t find_device(void) {
    CFMutableDictionaryRef match = IOServiceMatching(kIOUSBDeviceClassName);
    if (!match) return 0;
    int32_t vid = VID, pid = PID;
    CFNumberRef cfVid = CFNumberCreate(NULL, kCFNumberSInt32Type, &vid);
    CFNumberRef cfPid = CFNumberCreate(NULL, kCFNumberSInt32Type, &pid);
    CFDictionarySetValue(match, CFSTR(kUSBVendorID), cfVid);
    CFDictionarySetValue(match, CFSTR(kUSBProductID), cfPid);
    CFRelease(cfVid); CFRelease(cfPid);
    io_iterator_t iter = 0;
    IOServiceGetMatchingServices(kIOMainPortDefault, match, &iter);
    io_service_t svc = IOIteratorNext(iter);
    IOObjectRelease(iter);
    return svc;
}

static int open_device(void) {
    io_service_t svc = find_device();
    if (!svc) {
        fprintf(stderr, "Insta360 Link not found on USB\n");
        return -1;
    }
    IOCFPlugInInterface **plug = NULL;
    SInt32 score;
    IOCreatePlugInInterfaceForService(svc, kIOUSBDeviceUserClientTypeID,
        kIOCFPlugInInterfaceID, &plug, &score);
    IOObjectRelease(svc);
    if (!plug) { fprintf(stderr, "USB plugin failed\n"); return -1; }

    (*plug)->QueryInterface(plug, CFUUIDGetUUIDBytes(kIOUSBDeviceInterfaceID), (void**)&g_dev);
    (*plug)->Release(plug);
    if (!g_dev) { fprintf(stderr, "Device interface failed\n"); return -1; }

    IOReturn rc = (*g_dev)->USBDeviceOpen(g_dev);
    if (rc != kIOReturnSuccess) rc = (*g_dev)->USBDeviceOpenSeize(g_dev);
    if (rc != kIOReturnSuccess) {
        fprintf(stderr, "Cannot open device (0x%x)\n", rc);
        (*g_dev)->Release(g_dev); g_dev = NULL;
        return -1;
    }
    return 0;
}

static void close_device(void) {
    if (g_dev) {
        (*g_dev)->USBDeviceClose(g_dev);
        (*g_dev)->Release(g_dev);
        g_dev = NULL;
    }
}

/* ─── UVC control transfers ──────────────────────────────────────── */

static int uvc_get(uint8_t request, int unit, int selector, void *data, int len) {
    IOUSBDevRequest req;
    req.bmRequestType = 0xA1;  /* GET, class, interface */
    req.bRequest = request;
    req.wValue = (selector << 8);
    req.wIndex = (unit << 8) | VC_INTERFACE;
    req.wLength = len;
    req.pData = data;
    req.wLenDone = 0;
    IOReturn rc = (*g_dev)->DeviceRequest(g_dev, &req);
    return rc == kIOReturnSuccess ? (int)req.wLenDone : -1;
}

static int uvc_set(int unit, int selector, void *data, int len) {
    IOUSBDevRequest req;
    req.bmRequestType = 0x21;  /* SET, class, interface */
    req.bRequest = UVC_SET_CUR;
    req.wValue = (selector << 8);
    req.wIndex = (unit << 8) | VC_INTERFACE;
    req.wLength = len;
    req.pData = data;
    req.wLenDone = 0;
    IOReturn rc = (*g_dev)->DeviceRequest(g_dev, &req);
    return rc == kIOReturnSuccess ? 0 : -1;
}

/* ─── Helper: read int16/int32 little-endian ─────────────────────── */

static int16_t rd16(const uint8_t *p) { return (int16_t)(p[0] | (p[1] << 8)); }
static int32_t rd32(const uint8_t *p) { return (int32_t)(p[0] | (p[1]<<8) | (p[2]<<16) | (p[3]<<24)); }
static void wr16(uint8_t *p, int16_t v) { p[0] = v & 0xFF; p[1] = (v >> 8) & 0xFF; }
static void wr32(uint8_t *p, int32_t v) { p[0]=v&0xFF; p[1]=(v>>8)&0xFF; p[2]=(v>>16)&0xFF; p[3]=(v>>24)&0xFF; }

/* ─── PTZ Control Functions ──────────────────────────────────────── */

typedef struct {
    int32_t pan, tilt;
    int16_t zoom;
} PTZPosition;

typedef struct {
    int32_t pan_min, pan_max, pan_res;
    int32_t tilt_min, tilt_max, tilt_res;
    int16_t zoom_min, zoom_max, zoom_res;
    int valid;
} PTZRange;

static PTZRange g_range = {0};

static int probe_pantilt_range(void) {
    uint8_t buf[8];
    int ret;

    printf("Pan/Tilt (CT_PANTILT_ABSOLUTE, unit %d, sel 0x%02x):\n",
        CAMERA_TERMINAL_ID, CT_PANTILT_ABSOLUTE);

    ret = uvc_get(UVC_GET_MIN, CAMERA_TERMINAL_ID, CT_PANTILT_ABSOLUTE, buf, 8);
    if (ret == 8) {
        g_range.pan_min = rd32(buf);
        g_range.tilt_min = rd32(buf+4);
        printf("  MIN: pan=%d tilt=%d\n", g_range.pan_min, g_range.tilt_min);
    } else {
        printf("  MIN: not supported (ret=%d)\n", ret);
        return -1;
    }

    ret = uvc_get(UVC_GET_MAX, CAMERA_TERMINAL_ID, CT_PANTILT_ABSOLUTE, buf, 8);
    if (ret == 8) {
        g_range.pan_max = rd32(buf);
        g_range.tilt_max = rd32(buf+4);
        printf("  MAX: pan=%d tilt=%d\n", g_range.pan_max, g_range.tilt_max);
    }

    ret = uvc_get(UVC_GET_RES, CAMERA_TERMINAL_ID, CT_PANTILT_ABSOLUTE, buf, 8);
    if (ret == 8) {
        g_range.pan_res = rd32(buf);
        g_range.tilt_res = rd32(buf+4);
        printf("  RES: pan=%d tilt=%d\n", g_range.pan_res, g_range.tilt_res);
    }

    ret = uvc_get(UVC_GET_DEF, CAMERA_TERMINAL_ID, CT_PANTILT_ABSOLUTE, buf, 8);
    if (ret == 8) {
        printf("  DEF: pan=%d tilt=%d\n", rd32(buf), rd32(buf+4));
    }

    ret = uvc_get(UVC_GET_CUR, CAMERA_TERMINAL_ID, CT_PANTILT_ABSOLUTE, buf, 8);
    if (ret == 8) {
        printf("  CUR: pan=%d tilt=%d\n", rd32(buf), rd32(buf+4));
    }

    return 0;
}

static int probe_zoom_range(void) {
    uint8_t buf[2];
    int ret;

    printf("Zoom (CT_ZOOM_ABSOLUTE, unit %d, sel 0x%02x):\n",
        CAMERA_TERMINAL_ID, CT_ZOOM_ABSOLUTE);

    ret = uvc_get(UVC_GET_MIN, CAMERA_TERMINAL_ID, CT_ZOOM_ABSOLUTE, buf, 2);
    if (ret == 2) {
        g_range.zoom_min = rd16(buf);
        printf("  MIN: %d\n", g_range.zoom_min);
    } else {
        printf("  MIN: not supported (ret=%d)\n", ret);
        return -1;
    }

    ret = uvc_get(UVC_GET_MAX, CAMERA_TERMINAL_ID, CT_ZOOM_ABSOLUTE, buf, 2);
    if (ret == 2) {
        g_range.zoom_max = rd16(buf);
        printf("  MAX: %d\n", g_range.zoom_max);
    }

    ret = uvc_get(UVC_GET_RES, CAMERA_TERMINAL_ID, CT_ZOOM_ABSOLUTE, buf, 2);
    if (ret == 2) {
        g_range.zoom_res = rd16(buf);
        printf("  RES: %d\n", g_range.zoom_res);
    }

    ret = uvc_get(UVC_GET_DEF, CAMERA_TERMINAL_ID, CT_ZOOM_ABSOLUTE, buf, 2);
    if (ret == 2) {
        printf("  DEF: %d\n", rd16(buf));
    }

    ret = uvc_get(UVC_GET_CUR, CAMERA_TERMINAL_ID, CT_ZOOM_ABSOLUTE, buf, 2);
    if (ret == 2) {
        printf("  CUR: %d\n", rd16(buf));
    }

    return 0;
}

static void probe_xu_ptz(void) {
    uint8_t buf[64];
    int ret;

    printf("\nExtension Unit %d (XU_MAIN) PTZ-related selectors:\n", XU_MAIN_ID);

    /* Scan all writable selectors for PTZ-like data */
    for (int sel = 1; sel <= 30; sel++) {
        uint8_t info = 0;
        ret = uvc_get(UVC_GET_INFO, XU_MAIN_ID, sel, &info, 1);
        if (ret != 1) continue;

        memset(buf, 0, 64);
        ret = uvc_get(UVC_GET_CUR, XU_MAIN_ID, sel, buf, 64);
        if (ret < 0) continue;

        /* Look for selectors with non-zero values that could be position data */
        int nonzero = 0;
        for (int i = 0; i < ret && i < 8; i++)
            if (buf[i]) nonzero++;

        if (nonzero > 0 && nonzero <= 8) {
            char rw[8] = "";
            if (info & 1) strcat(rw, "R");
            if (info & 2) strcat(rw, "W");
            printf("  SEL %2d [%s]: ", sel, rw);
            for (int i = 0; i < 8 && i < ret; i++) printf("%02x ", buf[i]);
            if (ret > 8) printf("...");
            printf(" (as int32: %d, %d)\n", rd32(buf), rd32(buf+4));
        }
    }
}

static int get_position(PTZPosition *pos) {
    uint8_t buf[8];

    int ret = uvc_get(UVC_GET_CUR, CAMERA_TERMINAL_ID, CT_PANTILT_ABSOLUTE, buf, 8);
    if (ret == 8) {
        pos->pan = rd32(buf);
        pos->tilt = rd32(buf+4);
    } else {
        pos->pan = pos->tilt = 0;
    }

    ret = uvc_get(UVC_GET_CUR, CAMERA_TERMINAL_ID, CT_ZOOM_ABSOLUTE, buf, 2);
    if (ret == 2) {
        pos->zoom = rd16(buf);
    } else {
        pos->zoom = 0;
    }

    return 0;
}

static int set_pantilt(int32_t pan, int32_t tilt) {
    uint8_t buf[8];
    wr32(buf, pan);
    wr32(buf+4, tilt);
    int ret = uvc_set(CAMERA_TERMINAL_ID, CT_PANTILT_ABSOLUTE, buf, 8);
    if (ret == 0) {
        printf("Pan/Tilt set: pan=%d tilt=%d\n", pan, tilt);
    } else {
        fprintf(stderr, "Pan/Tilt SET failed\n");
    }
    return ret;
}

static int set_zoom(int16_t zoom) {
    uint8_t buf[2];
    wr16(buf, zoom);
    int ret = uvc_set(CAMERA_TERMINAL_ID, CT_ZOOM_ABSOLUTE, buf, 2);
    if (ret == 0) {
        printf("Zoom set: %d\n", zoom);
    } else {
        fprintf(stderr, "Zoom SET failed\n");
    }
    return ret;
}

static int set_position(int32_t pan, int32_t tilt, int16_t zoom) {
    int r1 = set_pantilt(pan, tilt);
    int r2 = set_zoom(zoom);
    return (r1 == 0 && r2 == 0) ? 0 : -1;
}

/* ─── Presets ─────────────────────────────────────────────────────── */

typedef struct {
    const char *name;
    int32_t pan, tilt;
    int16_t zoom;
} Preset;

/*
 * Presets — pan/tilt in arc-seconds (3600 = 1 degree), zoom 100-400
 * Pan:  -522000 to 522000 (±145°)
 * Tilt: -324000 to 360000 (-90° to +100°)
 * Zoom: 100 (1x) to 400 (4x)
 */
static Preset presets[] = {
    { "desk",       0,       -36000,  150 },  /* center, slight down, slight zoom */
    { "whiteboard", 180000,  72000,   100 },  /* 50° right, 20° up, wide */
    { "wide",       0,       0,       100 },  /* center, no zoom */
    { "close",      0,       -18000,  300 },  /* center, slight down, 3x zoom */
    { "home",       0,       0,       100 },  /* dead center */
    { "left",       -180000, 0,       100 },  /* 50° left */
    { "right",      180000,  0,       100 },  /* 50° right */
    { NULL, 0, 0, 0 }
};

static Preset *find_preset(const char *name) {
    for (Preset *p = presets; p->name; p++) {
        if (strcasecmp(p->name, name) == 0) return p;
    }
    return NULL;
}

/* ─── Wake integration ────────────────────────────────────────────── */

static int wake_camera(void) {
    io_service_t svc = find_device();
    if (!svc) return -1;

    IOCFPlugInInterface **plug = NULL;
    SInt32 score;
    IOCreatePlugInInterfaceForService(svc, kIOUSBDeviceUserClientTypeID,
        kIOCFPlugInInterfaceID, &plug, &score);
    IOObjectRelease(svc);
    if (!plug) return -1;

    IOUSBDeviceInterface **dev = NULL;
    (*plug)->QueryInterface(plug, CFUUIDGetUUIDBytes(kIOUSBDeviceInterfaceID), (void**)&dev);
    (*plug)->Release(plug);
    if (!dev) return -1;

    IOReturn rc = (*dev)->USBDeviceOpen(dev);
    if (rc) rc = (*dev)->USBDeviceOpenSeize(dev);
    if (rc) { (*dev)->Release(dev); return -1; }

    rc = (*dev)->USBDeviceReEnumerate(dev, 0);
    (*dev)->Release(dev);

    if (rc != kIOReturnSuccess) return -1;

    printf("Wake signal sent, waiting for camera...\n");
    for (int i = 0; i < 10; i++) {
        sleep(1);
        svc = find_device();
        if (svc) { IOObjectRelease(svc); return 0; }
    }
    return -1;
}

/* ─── Main ────────────────────────────────────────────────────────── */

static void print_help(void) {
    printf("insta360-ptz — Pan/Tilt/Zoom control for Insta360 Link\n\n");
    printf("Usage:\n");
    printf("  insta360-ptz --probe                    Discover control ranges\n");
    printf("  insta360-ptz --get                      Get current position\n");
    printf("  insta360-ptz --pan <val> --tilt <val>   Set pan/tilt (absolute)\n");
    printf("  insta360-ptz --zoom <val>               Set zoom (absolute)\n");
    printf("  insta360-ptz --preset <name>            Apply preset (desk/whiteboard/wide/home)\n");
    printf("  insta360-ptz --home                     Center camera\n");
    printf("  insta360-ptz --wake                     Wake camera from sleep\n");
    printf("  insta360-ptz --list                     List presets\n");
}

int main(int argc, char *argv[]) {
    if (argc < 2 || strcmp(argv[1], "--help") == 0 || strcmp(argv[1], "-h") == 0) {
        print_help();
        return 0;
    }

    /* Handle --wake before opening device (re-enumerate disconnects it) */
    if (strcmp(argv[1], "--wake") == 0) {
        return wake_camera() == 0 ? 0 : 1;
    }

    if (open_device() < 0) return 1;

    int ret = 0;

    if (strcmp(argv[1], "--probe") == 0) {
        printf("=== Insta360 Link PTZ Probe ===\n\n");
        probe_pantilt_range();
        printf("\n");
        probe_zoom_range();
        probe_xu_ptz();

    } else if (strcmp(argv[1], "--get") == 0) {
        PTZPosition pos;
        get_position(&pos);
        printf("pan=%d tilt=%d zoom=%d\n", pos.pan, pos.tilt, pos.zoom);

    } else if (strcmp(argv[1], "--home") == 0) {
        ret = set_position(0, 0, g_range.zoom_min);

    } else if (strcmp(argv[1], "--preset") == 0) {
        if (argc < 3) { fprintf(stderr, "Usage: --preset <name>\n"); ret = 1; }
        else {
            Preset *p = find_preset(argv[2]);
            if (p) {
                printf("Applying preset: %s\n", p->name);
                ret = set_position(p->pan, p->tilt, p->zoom);
            } else {
                fprintf(stderr, "Unknown preset: %s\n", argv[2]);
                fprintf(stderr, "Available: desk, whiteboard, wide, home\n");
                ret = 1;
            }
        }

    } else if (strcmp(argv[1], "--list") == 0) {
        printf("Presets:\n");
        for (Preset *p = presets; p->name; p++)
            printf("  %-12s  pan=%-6d tilt=%-6d zoom=%d\n",
                p->name, p->pan, p->tilt, p->zoom);

    } else {
        /* Parse --pan/--tilt/--zoom arguments */
        int32_t pan = 0, tilt = 0;
        int16_t zoom = -1;
        int has_pt = 0, has_z = 0;

        for (int i = 1; i < argc; i++) {
            if (strcmp(argv[i], "--pan") == 0 && i+1 < argc) {
                pan = atoi(argv[++i]); has_pt = 1;
            } else if (strcmp(argv[i], "--tilt") == 0 && i+1 < argc) {
                tilt = atoi(argv[++i]); has_pt = 1;
            } else if (strcmp(argv[i], "--zoom") == 0 && i+1 < argc) {
                zoom = atoi(argv[++i]); has_z = 1;
            }
        }

        if (has_pt) {
            /* If only pan or tilt given, keep the other at current value */
            PTZPosition cur;
            get_position(&cur);
            int found_pan = 0, found_tilt = 0;
            for (int i = 1; i < argc; i++) {
                if (strcmp(argv[i], "--pan") == 0) found_pan = 1;
                if (strcmp(argv[i], "--tilt") == 0) found_tilt = 1;
            }
            if (!found_pan) pan = cur.pan;
            if (!found_tilt) tilt = cur.tilt;
            ret = set_pantilt(pan, tilt);
        }
        if (has_z) {
            ret |= set_zoom(zoom);
        }
        if (!has_pt && !has_z) {
            fprintf(stderr, "No action specified. Try --help\n");
            ret = 1;
        }
    }

    close_device();
    return ret;
}
