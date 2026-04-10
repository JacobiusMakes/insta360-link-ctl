/*
 * insta360-wake — Wake Insta360 Link camera via USB re-enumerate
 *
 * The Insta360 Link enters firmware standby when idle. Standard UVC and
 * AVFoundation commands don't wake the gimbal/sensor. However, forcing a
 * USB re-enumerate (disconnect + reconnect on the bus) causes the firmware
 * to boot fresh with the gimbal active.
 *
 * No dependencies — uses macOS native IOKit framework only.
 * No Insta360 app required.
 *
 * Build:  clang -framework IOKit -framework CoreFoundation -O2 -o insta360-wake insta360-wake.c
 * Usage:  ./insta360-wake              # one-shot wake
 *         ./insta360-wake --keepalive   # wake + re-wake every 4 minutes
 *         ./insta360-wake --status      # check camera state
 */

#include <stdio.h>
#include <string.h>
#include <unistd.h>
#include <signal.h>
#include <time.h>
#include <mach/mach.h>
#include <IOKit/IOKitLib.h>
#include <IOKit/IOCFPlugIn.h>
#include <IOKit/usb/IOUSBLib.h>
#include <CoreFoundation/CoreFoundation.h>

#define VID 0x2e1a
#define PID 0x4c01
#define KEEPALIVE_INTERVAL 240  /* 4 minutes — re-enumerate before sleep timeout */

static volatile int g_running = 1;

static void ts(char *buf, size_t len) {
    time_t t = time(NULL);
    struct tm *tm = localtime(&t);
    strftime(buf, len, "%H:%M:%S", tm);
}

#define LOG(fmt, ...) do { \
    char _t[16]; ts(_t, sizeof(_t)); \
    printf("[%s] " fmt "\n", _t, ##__VA_ARGS__); \
    fflush(stdout); \
} while(0)

static io_service_t find_device(void) {
    CFMutableDictionaryRef match = IOServiceMatching(kIOUSBDeviceClassName);
    if (!match) return 0;
    int32_t vid = VID, pid = PID;
    CFNumberRef cfVid = CFNumberCreate(NULL, kCFNumberSInt32Type, &vid);
    CFNumberRef cfPid = CFNumberCreate(NULL, kCFNumberSInt32Type, &pid);
    CFDictionarySetValue(match, CFSTR(kUSBVendorID), cfVid);
    CFDictionarySetValue(match, CFSTR(kUSBProductID), cfPid);
    CFRelease(cfVid);
    CFRelease(cfPid);

    io_iterator_t iter = 0;
    kern_return_t kr = IOServiceGetMatchingServices(kIOMainPortDefault, match, &iter);
    if (kr != KERN_SUCCESS) return 0;
    io_service_t svc = IOIteratorNext(iter);
    IOObjectRelease(iter);
    return svc;
}

static int wake_camera(void) {
    io_service_t device = find_device();
    if (!device) {
        LOG("Insta360 Link not found on USB bus");
        return -1;
    }

    IOCFPlugInInterface **plug = NULL;
    SInt32 score;
    kern_return_t kr = IOCreatePlugInInterfaceForService(device,
        kIOUSBDeviceUserClientTypeID, kIOCFPlugInInterfaceID, &plug, &score);
    IOObjectRelease(device);

    if (kr != KERN_SUCCESS || !plug) {
        LOG("Failed to create USB plugin interface");
        return -1;
    }

    IOUSBDeviceInterface **dev = NULL;
    (*plug)->QueryInterface(plug, CFUUIDGetUUIDBytes(kIOUSBDeviceInterfaceID), (void **)&dev);
    (*plug)->Release(plug);

    if (!dev) {
        LOG("Failed to get USB device interface");
        return -1;
    }

    IOReturn rc = (*dev)->USBDeviceOpen(dev);
    if (rc != kIOReturnSuccess) {
        rc = (*dev)->USBDeviceOpenSeize(dev);
        if (rc != kIOReturnSuccess) {
            LOG("Cannot open USB device (0x%x)", rc);
            (*dev)->Release(dev);
            return -1;
        }
    }

    /* THE WAKE COMMAND: force USB re-enumerate */
    rc = (*dev)->USBDeviceReEnumerate(dev, 0);
    /* Don't close after re-enumerate — device is disconnecting */
    (*dev)->Release(dev);

    if (rc != kIOReturnSuccess) {
        LOG("Re-enumerate failed (0x%x)", rc);
        return -1;
    }

    LOG("Wake signal sent — camera re-enumerating...");

    /* Wait for device to re-appear on the bus */
    for (int i = 0; i < 10; i++) {
        sleep(1);
        io_service_t s = find_device();
        if (s) {
            IOObjectRelease(s);
            LOG("Insta360 Link is awake!");

            /*
             * Re-enumerate disconnects/reconnects the USB audio interface too.
             * CoreAudio's HAL system can deadlock if it was mid-enumeration.
             * Restart coreaudiod to clear any stale mutex state.
             * (coreaudiod auto-relaunches immediately via launchd)
             */
            sleep(1);
            system("killall coreaudiod 2>/dev/null");
            LOG("CoreAudio reset (prevents device enumeration deadlock)");

            return 0;
        }
    }

    LOG("Device hasn't re-appeared after 10s — check USB connection");
    return -1;
}

static void show_status(void) {
    io_service_t svc = find_device();
    if (svc) {
        LOG("Insta360 Link: CONNECTED (VID=0x%04x PID=0x%04x)", VID, PID);
        IOObjectRelease(svc);
    } else {
        LOG("Insta360 Link: NOT FOUND — check USB connection");
    }
}

static void sighandler(int sig) {
    (void)sig;
    g_running = 0;
}

static void keepalive_mode(void) {
    signal(SIGINT, sighandler);
    signal(SIGTERM, sighandler);

    LOG("Keepalive mode — re-enumerate every %d seconds", KEEPALIVE_INTERVAL);
    LOG("Press Ctrl+C to stop\n");

    /* Initial wake */
    wake_camera();

    while (g_running) {
        for (int i = 0; i < KEEPALIVE_INTERVAL && g_running; i++)
            sleep(1);

        if (!g_running) break;

        io_service_t svc = find_device();
        if (svc) {
            IOObjectRelease(svc);
            LOG("Keepalive: re-enumerating...");
            wake_camera();
        } else {
            LOG("Keepalive: device not found — waiting...");
        }
    }
    LOG("Keepalive stopped");
}

int main(int argc, char *argv[]) {
    if (argc > 1) {
        if (strcmp(argv[1], "--keepalive") == 0 || strcmp(argv[1], "-k") == 0) {
            keepalive_mode();
            return 0;
        }
        if (strcmp(argv[1], "--status") == 0 || strcmp(argv[1], "-s") == 0) {
            show_status();
            return 0;
        }
        if (strcmp(argv[1], "--help") == 0 || strcmp(argv[1], "-h") == 0) {
            printf("insta360-wake — Wake Insta360 Link without the controller app\n\n");
            printf("Usage:\n");
            printf("  insta360-wake              One-shot wake\n");
            printf("  insta360-wake --keepalive   Stay running, re-wake every 4 min\n");
            printf("  insta360-wake --status      Check USB connection\n");
            printf("  insta360-wake --help        This help\n\n");
            printf("How it works:\n");
            printf("  Forces a USB re-enumerate which causes the camera firmware\n");
            printf("  to reboot with gimbal and sensor active. No Insta360 app needed.\n");
            return 0;
        }
        fprintf(stderr, "Unknown option: %s (try --help)\n", argv[1]);
        return 1;
    }

    return wake_camera() == 0 ? 0 : 1;
}
