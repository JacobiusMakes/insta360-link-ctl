/*
 * Dump full USB descriptor tree for Insta360 Link
 * This reveals all Extension Units, their GUIDs, selectors, and control sizes
 */
#include <stdio.h>
#include <string.h>
#include <libusb-1.0/libusb.h>

#define VID 0x2e1a
#define PID 0x4c01

/* UVC descriptor subtypes */
#define UVC_VC_HEADER          0x01
#define UVC_VC_INPUT_TERMINAL  0x02
#define UVC_VC_OUTPUT_TERMINAL 0x03
#define UVC_VC_SELECTOR_UNIT   0x04
#define UVC_VC_PROCESSING_UNIT 0x05
#define UVC_VC_EXTENSION_UNIT  0x06

static void dump_hex(const uint8_t *data, int len) {
    for (int i = 0; i < len; i++) {
        printf("%02x ", data[i]);
        if ((i + 1) % 16 == 0) printf("\n    ");
    }
    printf("\n");
}

static void print_guid(const uint8_t *guid) {
    printf("%02X%02X%02X%02X-%02X%02X-%02X%02X-%02X%02X-%02X%02X%02X%02X%02X%02X",
        guid[3], guid[2], guid[1], guid[0],
        guid[5], guid[4],
        guid[7], guid[6],
        guid[8], guid[9],
        guid[10], guid[11], guid[12], guid[13], guid[14], guid[15]);
}

static void parse_uvc_descriptors(const uint8_t *data, int len) {
    int pos = 0;
    while (pos < len) {
        int bLength = data[pos];
        if (bLength < 2 || pos + bLength > len) break;

        uint8_t bDescriptorType = data[pos + 1];

        /* CS_INTERFACE = 0x24 */
        if (bDescriptorType == 0x24 && bLength >= 3) {
            uint8_t bDescriptorSubtype = data[pos + 2];

            switch (bDescriptorSubtype) {
            case UVC_VC_HEADER:
                printf("\n  === VC_HEADER ===\n");
                if (bLength >= 12) {
                    printf("    UVC Version: %d.%02d\n", data[pos+4], data[pos+3]);
                    printf("    Total Length: %d\n", data[pos+5] | (data[pos+6] << 8));
                    printf("    Clock Freq: %u Hz\n",
                        data[pos+7] | (data[pos+8]<<8) | (data[pos+9]<<16) | (data[pos+10]<<24));
                    printf("    Streaming Interfaces: %d\n", data[pos+11]);
                }
                break;

            case UVC_VC_INPUT_TERMINAL:
                printf("\n  === INPUT TERMINAL ===\n");
                if (bLength >= 8) {
                    printf("    Terminal ID: %d\n", data[pos+3]);
                    printf("    Terminal Type: 0x%04x", data[pos+4] | (data[pos+5]<<8));
                    uint16_t tt = data[pos+4] | (data[pos+5]<<8);
                    if (tt == 0x0201) printf(" (ITT_CAMERA)");
                    printf("\n");
                    printf("    Associated Terminal: %d\n", data[pos+6]);
                }
                break;

            case UVC_VC_OUTPUT_TERMINAL:
                printf("\n  === OUTPUT TERMINAL ===\n");
                if (bLength >= 9) {
                    printf("    Terminal ID: %d\n", data[pos+3]);
                    printf("    Terminal Type: 0x%04x\n", data[pos+4] | (data[pos+5]<<8));
                    printf("    Source ID: %d\n", data[pos+7]);
                }
                break;

            case UVC_VC_PROCESSING_UNIT:
                printf("\n  === PROCESSING UNIT ===\n");
                if (bLength >= 8) {
                    printf("    Unit ID: %d\n", data[pos+3]);
                    printf("    Source ID: %d\n", data[pos+4]);
                    printf("    Max Multiplier: %d\n", data[pos+5] | (data[pos+6]<<8));
                    printf("    Control Size: %d\n", data[pos+7]);
                    if (bLength > 8 && data[pos+7] > 0) {
                        printf("    Controls: ");
                        for (int i = 0; i < data[pos+7] && pos+8+i < pos+bLength; i++)
                            printf("0x%02x ", data[pos+8+i]);
                        printf("\n");
                    }
                }
                break;

            case UVC_VC_EXTENSION_UNIT:
                printf("\n  *** EXTENSION UNIT (this is what we need!) ***\n");
                if (bLength >= 24) {
                    printf("    Unit ID: %d\n", data[pos+3]);
                    printf("    GUID: ");
                    print_guid(&data[pos+4]);
                    printf("\n");
                    printf("    Num Controls: %d\n", data[pos+20]);
                    printf("    Num Input Pins: %d\n", data[pos+21]);
                    if (bLength > 22 + data[pos+21]) {
                        int controlSize = data[pos+22+data[pos+21]];
                        printf("    Control Size: %d bytes\n", controlSize);
                        printf("    Control Bitmap: ");
                        for (int i = 0; i < controlSize; i++) {
                            uint8_t byte = data[pos+23+data[pos+21]+i];
                            printf("0x%02x ", byte);
                            /* Decode which selectors are available */
                            for (int bit = 0; bit < 8; bit++) {
                                if (byte & (1 << bit)) {
                                    printf("(sel %d) ", i*8 + bit + 1);
                                }
                            }
                        }
                        printf("\n");
                    }
                }
                printf("    Raw: ");
                dump_hex(&data[pos], bLength);
                break;

            case UVC_VC_SELECTOR_UNIT:
                printf("\n  === SELECTOR UNIT ===\n");
                printf("    Unit ID: %d\n", data[pos+3]);
                break;
            }
        }
        pos += bLength;
    }
}

int main() {
    libusb_context *ctx = NULL;
    libusb_device **devs;
    ssize_t cnt;

    libusb_init(&ctx);
    cnt = libusb_get_device_list(ctx, &devs);

    for (ssize_t i = 0; i < cnt; i++) {
        struct libusb_device_descriptor desc;
        libusb_get_device_descriptor(devs[i], &desc);

        if (desc.idVendor != VID || desc.idProduct != PID) continue;

        printf("=== Insta360 Link (VID=0x%04x PID=0x%04x) ===\n", VID, PID);
        printf("Device Class: %d SubClass: %d Protocol: %d\n",
            desc.bDeviceClass, desc.bDeviceSubClass, desc.bDeviceProtocol);
        printf("Num Configurations: %d\n\n", desc.bNumConfigurations);

        struct libusb_config_descriptor *config;
        libusb_get_active_config_descriptor(devs[i], &config);

        printf("Configuration %d: %d interfaces\n", config->bConfigurationValue, config->bNumInterfaces);

        for (int j = 0; j < config->bNumInterfaces; j++) {
            const struct libusb_interface *iface = &config->interface[j];
            for (int k = 0; k < iface->num_altsetting; k++) {
                const struct libusb_interface_descriptor *alt = &iface->altsetting[k];
                printf("\n--- Interface %d Alt %d ---\n", alt->bInterfaceNumber, alt->bAlternateSetting);
                printf("  Class: %d", alt->bInterfaceClass);
                if (alt->bInterfaceClass == 14) printf(" (Video)");
                else if (alt->bInterfaceClass == 1) printf(" (Audio)");
                printf("  SubClass: %d", alt->bInterfaceSubClass);
                if (alt->bInterfaceClass == 14 && alt->bInterfaceSubClass == 1) printf(" (VideoControl)");
                else if (alt->bInterfaceClass == 14 && alt->bInterfaceSubClass == 2) printf(" (VideoStreaming)");
                printf("  Protocol: %d\n", alt->bInterfaceProtocol);
                printf("  Num Endpoints: %d\n", alt->bNumEndpoints);

                for (int e = 0; e < alt->bNumEndpoints; e++) {
                    const struct libusb_endpoint_descriptor *ep = &alt->endpoint[e];
                    printf("  EP 0x%02x: %s %s maxpacket=%d\n",
                        ep->bEndpointAddress,
                        (ep->bEndpointAddress & 0x80) ? "IN " : "OUT",
                        (ep->bmAttributes & 3) == 1 ? "Isochronous" :
                        (ep->bmAttributes & 3) == 2 ? "Bulk" :
                        (ep->bmAttributes & 3) == 3 ? "Interrupt" : "Control",
                        ep->wMaxPacketSize);
                }

                /* Parse class-specific descriptors (this is where XUs live) */
                if (alt->extra_length > 0) {
                    printf("  Class-specific descriptors (%d bytes):\n", alt->extra_length);
                    parse_uvc_descriptors(alt->extra, alt->extra_length);
                }
            }
        }

        libusb_free_config_descriptor(config);
    }

    libusb_free_device_list(devs, 1);
    libusb_exit(ctx);
    return 0;
}
