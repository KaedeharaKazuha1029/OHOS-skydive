/*
 * Compile-time libusb stub for the in-app OHOS HDC host build.
 *
 * The embedded host only uses the TCP transport to reach the phone's own
 * hdc daemon (wireless debugging). USB transport is unreachable inside an
 * application sandbox, so every libusb entry point is a no-op that reports
 * "no device" and no USB session is ever enumerated.
 */
#ifndef HDC_OHOS_LIBUSB_STUB_H
#define HDC_OHOS_LIBUSB_STUB_H

#include <stddef.h>
#include <stdint.h>
#include <string.h>
#include <sys/time.h>

#ifdef __cplusplus
extern "C" {
#endif

#define LIBUSB_CALL
#define LIBUSB_SUCCESS 0
#define LIBUSB_ERROR_NO_DEVICE (-4)
#define LIBUSB_ERROR_NOT_SUPPORTED (-5)
#define LIBUSB_ERROR_INVALID_PARAM (-2)
#define LIBUSB_ERROR_IO (-1)
#define LIBUSB_ERROR_OTHER (-99)
#define LIBUSB_ERROR_TIMEOUT (-7)

#define LIBUSB_CLASS_PER_INTERFACE 0
#define LIBUSB_TRANSFER_TYPE_BULK 2
#define LIBUSB_ENDPOINT_IN 0x80
#define LIBUSB_ENDPOINT_OUT 0x00

#define LIBUSB_TRANSFER_COMPLETED 0
#define LIBUSB_TRANSFER_ERROR 1
#define LIBUSB_TRANSFER_TIMED_OUT 2
#define LIBUSB_TRANSFER_CANCELLED 3
#define LIBUSB_TRANSFER_STALL 4
#define LIBUSB_TRANSFER_NO_DEVICE 5
#define LIBUSB_TRANSFER_OVERFLOW 6


#define LIBUSB_LOG_CB_CONTEXT 0
#define LIBUSB_LOG_CB_GLOBAL 1
#define LIBUSB_OPTION_LOG_LEVEL 0

typedef struct libusb_context libusb_context;
typedef struct libusb_device libusb_device;
typedef struct libusb_device_handle libusb_device_handle;

typedef enum libusb_log_level {
    LIBUSB_LOG_LEVEL_NONE = 0,
    LIBUSB_LOG_LEVEL_ERROR = 1,
    LIBUSB_LOG_LEVEL_WARNING = 2,
    LIBUSB_LOG_LEVEL_INFO = 3,
    LIBUSB_LOG_LEVEL_DEBUG = 4
} libusb_log_level;

typedef enum libusb_hotplug_event {
    LIBUSB_HOTPLUG_EVENT_DEVICE_ARRIVED = 0x01,
    LIBUSB_HOTPLUG_EVENT_DEVICE_LEFT = 0x02
} libusb_hotplug_event;

typedef int (*libusb_hotplug_callback_fn)(libusb_context *ctx, libusb_device *device,
                                          libusb_hotplug_event event, void *user_data);

typedef void (*libusb_log_cb)(libusb_context *ctx, enum libusb_log_level level,
                              const char *str);

struct libusb_device_descriptor {
    uint8_t bLength;
    uint8_t bDescriptorType;
    uint16_t bcdUSB;
    uint8_t bDeviceClass;
    uint8_t bDeviceSubClass;
    uint8_t bDeviceProtocol;
    uint8_t bMaxPacketSize0;
    uint16_t idVendor;
    uint16_t idProduct;
    uint16_t bcdDevice;
    uint8_t iManufacturer;
    uint8_t iProduct;
    uint8_t iSerialNumber;
    uint8_t bNumConfigurations;
};

struct libusb_endpoint_descriptor {
    uint8_t bLength;
    uint8_t bDescriptorType;
    uint8_t bEndpointAddress;
    uint8_t bmAttributes;
    uint16_t wMaxPacketSize;
    uint8_t bInterval;
    uint8_t bRefresh;
    uint8_t bSynchAddress;
    const uint8_t *extra;
    int extra_length;
};

struct libusb_interface_descriptor {
    uint8_t bLength;
    uint8_t bDescriptorType;
    uint8_t bInterfaceNumber;
    uint8_t bAlternateSetting;
    uint8_t bNumEndpoints;
    uint8_t bInterfaceClass;
    uint8_t bInterfaceSubClass;
    uint8_t bInterfaceProtocol;
    uint8_t iInterface;
    const struct libusb_endpoint_descriptor *endpoint;
    const uint8_t *extra;
    int extra_length;
};

struct libusb_interface {
    const struct libusb_interface_descriptor *altsetting;
    int num_altsetting;
};

struct libusb_config_descriptor {
    uint8_t bLength;
    uint8_t bDescriptorType;
    uint16_t wTotalLength;
    uint8_t bNumInterfaces;
    uint8_t bConfigurationValue;
    uint8_t iConfiguration;
    uint8_t bmAttributes;
    uint8_t MaxPower;
    const struct libusb_interface *interface;
    const uint8_t *extra;
    int extra_length;
};

struct libusb_transfer;

typedef void (*libusb_transfer_cb_fn)(struct libusb_transfer *transfer);

struct libusb_iso_packet_descriptor {
    unsigned int length;
    unsigned int actual_length;
    int status;
};

struct libusb_transfer {
    libusb_device_handle *dev_handle;
    uint8_t flags;
    unsigned char endpoint;
    unsigned char type;
    unsigned int timeout;
    int status;
    int length;
    int actual_length;
    libusb_transfer_cb_fn callback;
    void *user_data;
    unsigned char *buffer;
    int num_iso_packets;
    struct libusb_iso_packet_descriptor iso_packet_desc[1];
};

typedef struct libusb_control_setup {
    uint8_t bmRequestType;
    uint8_t bRequest;
    uint16_t wValue;
    uint16_t wIndex;
    uint16_t wLength;
} libusb_control_setup;

static inline int libusb_init(libusb_context **ctx)
{
    if (ctx != NULL) {
        *ctx = NULL;
    }
    return LIBUSB_ERROR_NOT_SUPPORTED;
}

static inline void libusb_exit(libusb_context *ctx)
{
    (void)ctx;
}

static inline int libusb_set_option(libusb_context *ctx, int option, ...)
{
    (void)ctx;
    (void)option;
    return LIBUSB_ERROR_NOT_SUPPORTED;
}

static inline int libusb_set_log_cb(libusb_context *ctx, libusb_log_cb cb, int mode)
{
    (void)ctx;
    (void)cb;
    (void)mode;
    return 0;
}

static inline int libusb_handle_events_timeout(libusb_context *ctx, struct timeval *tv)
{
    (void)ctx;
    (void)tv;
    return LIBUSB_ERROR_NOT_SUPPORTED;
}

static inline ssize_t libusb_get_device_list(libusb_context *ctx, libusb_device ***list)
{
    (void)ctx;
    if (list != NULL) {
        *list = NULL;
    }
    return 0;
}

static inline void libusb_free_device_list(libusb_device **list, int unref_devices)
{
    (void)list;
    (void)unref_devices;
}

static inline uint8_t libusb_get_bus_number(libusb_device *dev)
{
    (void)dev;
    return 0;
}

static inline uint8_t libusb_get_device_address(libusb_device *dev)
{
    (void)dev;
    return 0;
}

static inline int libusb_get_device_descriptor(libusb_device *dev,
                                               struct libusb_device_descriptor *desc)
{
    (void)dev;
    (void)desc;
    return LIBUSB_ERROR_NOT_SUPPORTED;
}

static inline int libusb_get_active_config_descriptor(libusb_device *dev,
                                                      struct libusb_config_descriptor **config)
{
    (void)dev;
    if (config != NULL) {
        *config = NULL;
    }
    return LIBUSB_ERROR_NOT_SUPPORTED;
}

static inline void libusb_free_config_descriptor(struct libusb_config_descriptor *config)
{
    (void)config;
}

static inline int libusb_get_string_descriptor_ascii(libusb_device_handle *dev_handle,
                                                     uint8_t desc_index, unsigned char *data,
                                                     int length)
{
    (void)dev_handle;
    (void)desc_index;
    (void)data;
    (void)length;
    return LIBUSB_ERROR_NOT_SUPPORTED;
}

static inline int libusb_open(libusb_device *dev, libusb_device_handle **dev_handle)
{
    (void)dev;
    if (dev_handle != NULL) {
        *dev_handle = NULL;
    }
    return LIBUSB_ERROR_NOT_SUPPORTED;
}

static inline void libusb_close(libusb_device_handle *dev_handle)
{
    (void)dev_handle;
}

static inline int libusb_kernel_driver_active(libusb_device_handle *dev_handle, int interface_number)
{
    (void)dev_handle;
    (void)interface_number;
    return LIBUSB_ERROR_NO_DEVICE;
}

static inline int libusb_claim_interface(libusb_device_handle *dev_handle, int interface_number)
{
    (void)dev_handle;
    (void)interface_number;
    return LIBUSB_ERROR_NOT_SUPPORTED;
}

static inline int libusb_release_interface(libusb_device_handle *dev_handle, int interface_number)
{
    (void)dev_handle;
    (void)interface_number;
    return LIBUSB_ERROR_NOT_SUPPORTED;
}

static inline int libusb_set_configuration(libusb_device_handle *dev, int configuration)
{
    (void)dev;
    (void)configuration;
    return LIBUSB_ERROR_NOT_SUPPORTED;
}

static inline int libusb_get_configuration(libusb_device_handle *dev, int *config)
{
    (void)dev;
    if (config != NULL) {
        *config = -1;
    }
    return LIBUSB_ERROR_NOT_SUPPORTED;
}

static inline struct libusb_transfer *libusb_alloc_transfer(int iso_packets)
{
    (void)iso_packets;
    return NULL;
}

static inline void libusb_free_transfer(struct libusb_transfer *transfer)
{
    (void)transfer;
}

static inline int libusb_submit_transfer(struct libusb_transfer *transfer)
{
    (void)transfer;
    return LIBUSB_ERROR_NOT_SUPPORTED;
}

static inline int libusb_cancel_transfer(struct libusb_transfer *transfer)
{
    (void)transfer;
    return LIBUSB_ERROR_NOT_SUPPORTED;
}

static inline int libusb_bulk_transfer(libusb_device_handle *dev_handle, unsigned char endpoint,
                                       unsigned char *data, int length, int *actual_length,
                                       unsigned int timeout)
{
    (void)dev_handle;
    (void)endpoint;
    (void)data;
    (void)length;
    (void)actual_length;
    (void)timeout;
    return LIBUSB_ERROR_NOT_SUPPORTED;
}

static inline const char *libusb_error_name(int error_code)
{
    (void)error_code;
    return "LIBUSB_STUB_ERROR";
}

static inline void libusb_fill_bulk_transfer(struct libusb_transfer *transfer,
                                             libusb_device_handle *dev_handle,
                                             unsigned char endpoint, unsigned char *buffer,
                                             int length, libusb_transfer_cb_fn callback,
                                             void *user_data, unsigned int timeout)
{
    if (transfer == NULL) {
        return;
    }
    transfer->dev_handle = dev_handle;
    transfer->endpoint = endpoint;
    transfer->type = LIBUSB_TRANSFER_TYPE_BULK;
    transfer->timeout = timeout;
    transfer->buffer = buffer;
    transfer->length = length;
    transfer->callback = callback;
    transfer->user_data = user_data;
    transfer->num_iso_packets = 0;
}

#ifdef __cplusplus
}
#endif

#endif
