/*
 * xu-bruteforce.c — Try all Extension Unit selectors to find the wake command
 * First reads (GET_CUR) each selector, then tries writing (SET_CUR) key ones
 */
#include <stdio.h>
#include <string.h>
#include <stdlib.h>
#include <unistd.h>
#include <libusb-1.0/libusb.h>

#define VID 0x2e1a
#define PID 0x4c01

/* UVC control requests */
#define UVC_SET_CUR  0x01
#define UVC_GET_CUR  0x81
#define UVC_GET_MIN  0x82
#define UVC_GET_MAX  0x83
#define UVC_GET_RES  0x84
#define UVC_GET_LEN  0x85
#define UVC_GET_INFO 0x86
#define UVC_GET_DEF  0x87

/* bmRequestType */
#define UVC_SET_IF  0x21
#define UVC_GET_IF  0xA1

/* Extension Units we found */
struct xu_info {
    int unit_id;
    const char *name;
    int max_selector;
};

static struct xu_info XUS[] = {
    { 9,  "FAF1672D (main)", 30 },
    { 10, "E307E649",         6 },
    { 11, "A8BD5DF2",         5 },
    { 0, NULL, 0 }
};

static void dump_hex(const uint8_t *data, int len) {
    for (int i = 0; i < len; i++)
        printf("%02x ", data[i]);
}

/* Get the data length for a selector via GET_LEN */
static int get_selector_len(libusb_device_handle *dev, int unit, int selector) {
    uint8_t buf[2] = {0};
    int ret = libusb_control_transfer(dev,
        UVC_GET_IF, UVC_GET_LEN,
        (selector << 8),
        (unit << 8) | 0,  /* interface 0 */
        buf, 2, 500);
    if (ret == 2)
        return buf[0] | (buf[1] << 8);
    return -1;
}

/* Read a selector value */
static int read_selector(libusb_device_handle *dev, int unit, int selector, uint8_t *buf, int len) {
    return libusb_control_transfer(dev,
        UVC_GET_IF, UVC_GET_CUR,
        (selector << 8),
        (unit << 8) | 0,
        buf, len, 500);
}

/* Write a selector value */
static int write_selector(libusb_device_handle *dev, int unit, int selector, uint8_t *buf, int len) {
    return libusb_control_transfer(dev,
        UVC_SET_IF, UVC_SET_CUR,
        (selector << 8),
        (unit << 8) | 0,
        buf, len, 500);
}

int main(int argc, char *argv[]) {
    int do_write = 0;
    if (argc > 1 && strcmp(argv[1], "--write") == 0)
        do_write = 1;

    libusb_context *ctx = NULL;
    libusb_init(&ctx);

    libusb_device_handle *dev = libusb_open_device_with_vid_pid(ctx, VID, PID);
    if (!dev) {
        fprintf(stderr, "Insta360 Link not found\n");
        return 1;
    }

    libusb_set_auto_detach_kernel_driver(dev, 1);
    printf("=== Insta360 Link Extension Unit Survey ===\n\n");

    for (struct xu_info *xu = XUS; xu->name; xu++) {
        printf("--- XU %d (%s) ---\n", xu->unit_id, xu->name);

        for (int sel = 1; sel <= xu->max_selector; sel++) {
            int len = get_selector_len(dev, xu->unit_id, sel);
            if (len <= 0) {
                /* Try with a fixed buffer if GET_LEN fails */
                len = 64;
            }
            if (len > 256) len = 256;

            uint8_t buf[256] = {0};
            int ret;

            /* GET_INFO to check if readable/writable */
            uint8_t info = 0;
            ret = libusb_control_transfer(dev,
                UVC_GET_IF, UVC_GET_INFO,
                (sel << 8), (xu->unit_id << 8) | 0,
                &info, 1, 500);

            char rw[16] = "";
            if (ret == 1) {
                if (info & 0x01) strcat(rw, "GET ");
                if (info & 0x02) strcat(rw, "SET ");
                if (info & 0x04) strcat(rw, "ASYNC ");
            }

            /* GET_CUR */
            ret = read_selector(dev, xu->unit_id, sel, buf, len);
            if (ret >= 0) {
                printf("  SEL %2d [%s] len=%d: ", sel, rw, ret);
                dump_hex(buf, ret > 32 ? 32 : ret);
                if (ret > 32) printf("...");
                printf("\n");
            } else if (ret == LIBUSB_ERROR_PIPE) {
                /* STALL = selector not supported */
            } else if (ret == LIBUSB_ERROR_TIMEOUT) {
                printf("  SEL %2d [%s] TIMEOUT\n", sel, rw);
            } else {
                printf("  SEL %2d [%s] err=%d\n", sel, rw, ret);
            }
        }
        printf("\n");
    }

    if (do_write) {
        printf("\n=== Attempting SET_CUR wake commands ===\n");
        printf("(Camera should be sleeping. Watch for gimbal movement!)\n\n");

        /* Try writing 0x01 to each writable selector — common "enable/on" value */
        for (struct xu_info *xu = XUS; xu->name; xu++) {
            for (int sel = 1; sel <= xu->max_selector; sel++) {
                uint8_t info = 0;
                int ret = libusb_control_transfer(dev,
                    UVC_GET_IF, UVC_GET_INFO,
                    (sel << 8), (xu->unit_id << 8) | 0,
                    &info, 1, 500);

                if (ret != 1 || !(info & 0x02)) continue; /* not writable */

                int len = get_selector_len(dev, xu->unit_id, sel);
                if (len <= 0) len = 1;
                if (len > 256) len = 256;

                /* Try value 0x01 (common "enable" value) */
                uint8_t buf[256] = {0};
                buf[0] = 0x01;
                ret = write_selector(dev, xu->unit_id, sel, buf, len);
                printf("  XU%d SEL%d SET 0x01 (len=%d) -> %d\n",
                    xu->unit_id, sel, len, ret);

                usleep(200000); /* 200ms between commands */
            }
        }

        printf("\nDid the camera wake up?\n");
    }

    libusb_close(dev);
    libusb_exit(ctx);
    return 0;
}
