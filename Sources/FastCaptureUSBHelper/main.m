// FastCaptureUSBHelper — Direct USB UVC P010 + Elgato HID + UAC Isochronous Audio helper.
// Runs in two modes:
//   --probe : Unprivileged JSON enumeration of UVC USB devices and descriptors.
//   --stream: Privileged exclusive IOUSBHost capture into caller-created POSIX shared memory.

#import <Foundation/Foundation.h>
#import <IOKit/IOCFPlugIn.h>
#import <IOKit/IOKitLib.h>
#import <IOKit/usb/IOUSBLib.h>
#import <IOUSBHost/IOUSBHost.h>

#include <errno.h>
#include <fcntl.h>
#include <mach/mach_time.h>
#include <signal.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <unistd.h>

#include "fc_elgato_hid.h"
#include "fc_ipc_protocol.h"
#include "fc_usb_descriptors.h"
#include "fc_uvc_frame.h"

static mach_timebase_info_data_t gTimebase;

static uint64_t monotonicNowNs(void) {
    if (gTimebase.denom == 0) {
        mach_timebase_info(&gTimebase);
    }
    uint64_t ticks = mach_absolute_time();
    return (uint64_t)((__uint128_t)ticks * gTimebase.numer / gTimebase.denom);
}

static NSNumber *registryNumber(io_service_t obj, CFStringRef key) {
    id val = CFBridgingRelease(IORegistryEntryCreateCFProperty(obj, key, kCFAllocatorDefault, 0));
    return [val isKindOfClass:[NSNumber class]] ? (NSNumber *)val : nil;
}

static NSString *registryString(io_service_t obj, CFStringRef key) {
    id val = CFBridgingRelease(IORegistryEntryCreateCFProperty(obj, key, kCFAllocatorDefault, 0));
    return [val isKindOfClass:[NSString class]] ? (NSString *)val : nil;
}

static uint32_t readLE32(const uint8_t *p) {
    return (uint32_t)p[0]
         | ((uint32_t)p[1] << 8)
         | ((uint32_t)p[2] << 16)
         | ((uint32_t)p[3] << 24);
}

static void writeLE32(uint8_t *p, uint32_t v) {
    p[0] = (uint8_t)(v & 0xffu);
    p[1] = (uint8_t)((v >> 8) & 0xffu);
    p[2] = (uint8_t)((v >> 16) & 0xffu);
    p[3] = (uint8_t)((v >> 24) & 0xffu);
}

// MARK: - Unprivileged Descriptor Probe (--probe)

static NSDictionary *configInfoToDictionary(const FCUSBConfigInfo *info) {
    NSMutableArray *formats = [NSMutableArray array];
    for (uint8_t i = 0; i < info->format_count; ++i) {
        const FCUVCFormatDescriptor *fmt = &info->formats[i];
        NSMutableArray *frames = [NSMutableArray array];
        for (uint8_t j = 0; j < fmt->frame_count; ++j) {
            const FCUVCFrameDescriptor *fr = &fmt->frames[j];
            NSMutableArray *intervals = [NSMutableArray array];
            for (uint8_t k = 0; k < fr->interval_count; ++k) {
                [intervals addObject:@(fr->intervals[k])];
            }
            [frames addObject:@{
                @"frameIndex": @(fr->frame_index),
                @"width": @(fr->width),
                @"height": @(fr->height),
                @"defaultInterval": @(fr->default_frame_interval),
                @"intervals": intervals,
                @"continuousIntervals": @(fr->continuous_intervals),
                @"minInterval": @(fr->min_interval),
                @"maxInterval": @(fr->max_interval),
                @"intervalStep": @(fr->interval_step),
                @"expectedFrameBytes": @(fc_uvc_expected_frame_bytes(fmt->kind, fr->width, fr->height, fmt->bits_per_pixel))
            }];
        }
        [formats addObject:@{
            @"formatIndex": @(fmt->format_index),
            @"fourCC": @(fmt->fourcc),
            @"isP010": @((BOOL)(fmt->kind == FC_UVC_PIXFMT_P010)),
            @"bitsPerPixel": @(fmt->bits_per_pixel),
            @"hasColorFormat": @(fmt->has_color_format),
            @"colorPrimaries": @(fmt->color_primaries),
            @"transferCharacteristics": @(fmt->transfer_characteristics),
            @"matrixCoefficients": @(fmt->matrix_coefficients),
            @"frames": frames
        }];
    }

    NSMutableArray *sampleRates = [NSMutableArray array];
    for (uint8_t i = 0; i < info->audio.sample_rate_count; ++i) {
        [sampleRates addObject:@(info->audio.sample_rates[i])];
    }

    NSDictionary *audioDict = @{
        @"present": @(info->audio.present),
        @"isUAC2": @(info->audio.is_uac2),
        @"controlInterface": @(info->audio.control_interface),
        @"streamingInterface": @(info->audio.streaming_interface),
        @"altSetting": @(info->audio.alt_setting),
        @"endpointAddress": @(info->audio.endpoint_address),
        @"maxPacketSize": @(info->audio.max_packet_size),
        @"interval": @(info->audio.interval),
        @"channels": @(info->audio.channels),
        @"subframeSize": @(info->audio.subframe_size),
        @"bitResolution": @(info->audio.bit_resolution),
        @"sampleRates": sampleRates,
        @"continuousSampleRate": @(info->audio.continuous_sample_rate),
        @"minSampleRate": @(info->audio.min_sample_rate),
        @"maxSampleRate": @(info->audio.max_sample_rate)
    };

    return @{
        @"configurationValue": @(info->configuration_value),
        @"bcdUVC": @(info->bcd_uvc),
        @"hasVideoControl": @(info->has_video_control),
        @"videoControlInterface": @(info->video_control_interface),
        @"hasVideoStreaming": @(info->has_video_streaming),
        @"videoStreamingInterface": @(info->video_streaming_interface),
        @"videoEndpointAddress": @(info->video_endpoint_address),
        @"videoEndpointMaxPacket": @(info->video_endpoint_max_packet),
        @"videoEndpointIsBulk": @(info->video_endpoint_is_bulk),
        @"hasHID": @(info->has_hid),
        @"hidInterface": @(info->hid_interface),
        @"formats": formats,
        @"audio": audioDict
    };
}

static int runProbe(void) {
    io_iterator_t iter = IO_OBJECT_NULL;
    kern_return_t kr = IOServiceGetMatchingServices(
        kIOMainPortDefault,
        IOServiceMatching("IOUSBHostDevice"),
        &iter
    );
    if (kr != KERN_SUCCESS) {
        fprintf(stderr, "IOServiceGetMatchingServices failed: 0x%08x\n", kr);
        return 1;
    }

    NSMutableArray *devices = [NSMutableArray array];
    io_service_t entry;
    while ((entry = IOIteratorNext(iter))) {
        @autoreleasepool {
            NSNumber *vid = registryNumber(entry, CFSTR("idVendor"));
            NSNumber *pid = registryNumber(entry, CFSTR("idProduct"));
            NSNumber *loc = registryNumber(entry, CFSTR("locationID"));
            NSString *name = registryString(entry, CFSTR("USB Product Name"))
                          ?: registryString(entry, CFSTR("kUSBProductString"))
                          ?: @"USB Device";
            uint64_t regID = 0;
            IORegistryEntryGetRegistryEntryID(entry, &regID);

            IOCFPlugInInterface **plugin = NULL;
            SInt32 score = 0;
            kern_return_t pr = IOCreatePlugInInterfaceForService(
                entry,
                kIOUSBDeviceUserClientTypeID,
                kIOCFPlugInInterfaceID,
                &plugin,
                &score
            );
            if (pr == KERN_SUCCESS && plugin != NULL) {
                IOUSBDeviceInterface **dev = NULL;
                HRESULT hr = (*plugin)->QueryInterface(
                    plugin,
                    CFUUIDGetUUIDBytes(kIOUSBDeviceInterfaceID),
                    (LPVOID *)&dev
                );
                (*plugin)->Release(plugin);
                if (hr == 0 && dev != NULL) {
                    UInt8 numConfigs = 0;
                    if ((*dev)->GetNumberOfConfigurations(dev, &numConfigs) == kIOReturnSuccess && numConfigs > 0) {
                        IOUSBConfigurationDescriptorPtr cfg = NULL;
                        if ((*dev)->GetConfigurationDescriptorPtr(dev, 0, &cfg) == kIOReturnSuccess && cfg != NULL) {
                            FCUSBConfigInfo info;
                            if (fc_parse_usb_config_descriptor((const uint8_t *)cfg, cfg->wTotalLength, &info) &&
                                info.has_video_streaming) {
                                BOOL hasP010 = NO;
                                for (uint8_t i = 0; i < info.format_count; ++i) {
                                    if (info.formats[i].kind == FC_UVC_PIXFMT_P010) {
                                        hasP010 = YES;
                                        break;
                                    }
                                }
                                [devices addObject:@{
                                    @"vendorID": vid ?: @0,
                                    @"productID": pid ?: @0,
                                    @"locationID": loc ?: @0,
                                    @"registryID": [NSString stringWithFormat:@"0x%llx", regID],
                                    @"productName": name,
                                    @"hasP010": @((BOOL)hasP010),
                                    @"isElgatoHD60X": @((BOOL)(vid.unsignedIntValue == FC_ELGATO_VID && pid.unsignedIntValue == FC_ELGATO_HD60X_PID)),
                                    @"config": configInfoToDictionary(&info)
                                }];
                            }
                        }
                    }
                    (*dev)->Release(dev);
                }
            }
            IOObjectRelease(entry);
        }
    }
    IOObjectRelease(iter);

    NSError *jsonError = nil;
    NSData *json = [NSJSONSerialization dataWithJSONObject:@{@"devices": devices}
                                                   options:NSJSONWritingPrettyPrinted
                                                     error:&jsonError];
    if (!json) {
        fprintf(stderr, "JSON serialization failed: %s\n", jsonError.localizedDescription.UTF8String);
        return 1;
    }
    fwrite(json.bytes, 1, json.length, stdout);
    fputc('\n', stdout);
    return 0;
}

// MARK: - USB Helpers

static io_service_t findDeviceByRegistryID(uint64_t targetID, NSNumber *expectedVID, NSNumber *expectedPID) {
    io_iterator_t iter = IO_OBJECT_NULL;
    if (IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOUSBHostDevice"), &iter) != KERN_SUCCESS) {
        return IO_OBJECT_NULL;
    }
    io_service_t found = IO_OBJECT_NULL;
    io_service_t entry;
    while ((entry = IOIteratorNext(iter))) {
        uint64_t regID = 0;
        if (IORegistryEntryGetRegistryEntryID(entry, &regID) == KERN_SUCCESS && regID == targetID) {
            if (expectedVID && ![registryNumber(entry, CFSTR("idVendor")) isEqual:expectedVID]) {
                IOObjectRelease(entry);
                continue;
            }
            if (expectedPID && ![registryNumber(entry, CFSTR("idProduct")) isEqual:expectedPID]) {
                IOObjectRelease(entry);
                continue;
            }
            found = entry;
            break;
        }
        IOObjectRelease(entry);
    }
    IOObjectRelease(iter);
    return found;
}

static io_service_t findInterface(io_service_t parent, int number, int usbClass, int subclass) {
    for (int attempt = 0; attempt < 60; ++attempt) {
        io_iterator_t iter = IO_OBJECT_NULL;
        if (IORegistryEntryGetChildIterator(parent, kIOServicePlane, &iter) != KERN_SUCCESS) {
            return IO_OBJECT_NULL;
        }
        io_service_t obj;
        while ((obj = IOIteratorNext(iter))) {
            if (IOObjectConformsTo(obj, "IOUSBHostInterface") &&
                [registryNumber(obj, CFSTR("bInterfaceNumber")) isEqual:@(number)] &&
                (usbClass < 0 || [registryNumber(obj, CFSTR("bInterfaceClass")) isEqual:@(usbClass)]) &&
                (subclass < 0 || [registryNumber(obj, CFSTR("bInterfaceSubClass")) isEqual:@(subclass)])) {
                break;
            }
            IOObjectRelease(obj);
        }
        IOObjectRelease(iter);
        if (obj != IO_OBJECT_NULL) {
            return obj;
        }
        usleep(50000);
    }
    return IO_OBJECT_NULL;
}

static BOOL sendVSControl(
    IOUSBHostInterface *vs,
    uint8_t interfaceNum,
    uint8_t request,
    uint8_t selector,
    NSMutableData *data,
    NSError **error
) {
    IOUSBDeviceRequest req = {
        .bmRequestType = (uint8_t)((request & 0x80u) ? 0xa1u : 0x21u),
        .bRequest = request,
        .wValue = (uint16_t)(selector << 8),
        .wIndex = interfaceNum,
        .wLength = (uint16_t)data.length
    };
    NSUInteger transferred = 0;
    BOOL ok = [vs sendDeviceRequest:req
                               data:data
                   bytesTransferred:&transferred
                  completionTimeout:1.5
                              error:error];
    if (!ok || transferred != data.length) {
        fprintf(stderr, "VS control op=0x%02x sel=%u transferred=%lu/%lu err=%s\n",
                request, selector, (unsigned long)transferred, (unsigned long)data.length,
                (error && *error) ? (*error).localizedDescription.UTF8String : "short transfer");
        return NO;
    }
    return YES;
}

static BOOL elgatoSetToneMappingOnInterface(
    IOUSBHostInterface *hid,
    uint8_t hidInterface,
    BOOL enabled,
    NSError **error
) {
    if (!hid) return NO;
    uint8_t report[FC_ELGATO_HID_OUTPUT_BYTES];
    fc_elgato_build_tonemap_report(report, enabled);
    NSMutableData *data = [NSMutableData dataWithBytes:report length:sizeof(report)];
    IOUSBDeviceRequest req = {
        .bmRequestType = 0x21,
        .bRequest = 0x09, // SET_REPORT
        .wValue = (uint16_t)(0x0200u | FC_ELGATO_HID_REPORT_ID_OUTPUT),
        .wIndex = hidInterface,
        .wLength = FC_ELGATO_HID_OUTPUT_BYTES
    };
    NSUInteger transferred = 0;
    BOOL ok = [hid sendDeviceRequest:req
                                data:data
                    bytesTransferred:&transferred
                   completionTimeout:2.0
                               error:error];
    fprintf(stderr, "HID SET_REPORT toneMapping=%s transferred=%lu/%u ok=%d\n",
            enabled ? "on" : "off", (unsigned long)transferred,
            FC_ELGATO_HID_OUTPUT_BYTES, ok);
    return ok && transferred == FC_ELGATO_HID_OUTPUT_BYTES;
}

static FCHDMIInfoFrameStatus elgatoReadHDRInfoFrameOnInterface(
    IOUSBHostInterface *hid,
    uint8_t hidInterface,
    NSTimeInterval timeout,
    FCHDMIHDRInfoFrame *outInfo,
    BOOL *outTransportOK,
    NSError **error
) {
    memset(outInfo, 0, sizeof(*outInfo));
    outInfo->eotf = FC_HDMI_EOTF_UNKNOWN;
    if (outTransportOK) *outTransportOK = NO;
    if (!hid) return FC_HDMI_INFOFRAME_INVALID;

    uint8_t query[FC_ELGATO_HID_OUTPUT_BYTES];
    fc_elgato_build_hdr_query_report(query);
    NSMutableData *data = [NSMutableData dataWithBytes:query length:sizeof(query)];
    IOUSBDeviceRequest setReq = {
        .bmRequestType = 0x21,
        .bRequest = 0x09,
        .wValue = (uint16_t)(0x0200u | FC_ELGATO_HID_REPORT_ID_OUTPUT),
        .wIndex = hidInterface,
        .wLength = FC_ELGATO_HID_OUTPUT_BYTES
    };
    NSUInteger transferred = 0;
    BOOL ok = [hid sendDeviceRequest:setReq
                                data:data
                    bytesTransferred:&transferred
                   completionTimeout:timeout
                               error:error];
    if (!ok || transferred != FC_ELGATO_HID_OUTPUT_BYTES) {
        return FC_HDMI_INFOFRAME_INVALID;
    }

    IOUSBDeviceRequest getReq = {
        .bmRequestType = 0xa1,
        .bRequest = 0x01, // GET_REPORT
        .wValue = (uint16_t)(0x0100u | FC_ELGATO_HID_REPORT_ID_INPUT),
        .wIndex = hidInterface,
        .wLength = FC_ELGATO_HID_GET_REPORT_LEN
    };
    NSMutableData *response = [NSMutableData dataWithLength:FC_ELGATO_HID_GET_REPORT_LEN];
    ok = [hid sendDeviceRequest:getReq
                           data:response
               bytesTransferred:&transferred
              completionTimeout:timeout
                          error:error];
    if (!ok) {
        return FC_HDMI_INFOFRAME_INVALID;
    }
    if (outTransportOK) *outTransportOK = YES;
    return fc_elgato_classify_hdr_report((const uint8_t *)response.bytes, transferred, outInfo);
}

// MARK: - Streaming Engine

enum {
    kBulkReadsInFlight = 128,
    kIsoRequestsInFlight = 6,
    kIsoFramesPerRequest = 8
};

typedef struct {
    NSUInteger bytes;
    IOReturn status;
    BOOL ready;
} BulkCompletion;

@interface USBStreamSession : NSObject {
    int _sockFD;
    FCSharedMemoryHeader *_shm;
    size_t _shmSize;
    uint8_t *_videoBase;
    float *_audioBase;

    io_service_t _card;
    FCUSBConfigInfo _config;
    BOOL _isElgatoHD60X;
    BOOL _restoreToneMapOnExit;
    BOOL _toneMapWasSentOff;

    IOUSBHostDevice *_device;
    IOUSBHostInterface *_vs;
    IOUSBHostPipe *_videoPipe;
    dispatch_queue_t _videoQueue;
    NSMutableArray<NSMutableData *> *_bulkBuffers;
    BulkCompletion _completed[kBulkReadsInFlight];
    NSUInteger _ringHead;
    NSUInteger _payloadSize;
    NSUInteger _frameBytes;
    FCUVCFrameAssembler _assembler;
    dispatch_group_t _videoPending;
    uint64_t _frameSequence;

    IOUSBHostInterface *_audioIface;
    IOUSBHostPipe *_audioPipe;
    dispatch_queue_t _audioQueue;
    dispatch_group_t _audioPending;
    NSMutableArray<NSMutableData *> *_isoBuffers;
    NSMutableArray<NSMutableData *> *_isoTxLists;
    uint64_t _audioFrameCursor;
    uint64_t _audioWriteIndex;
    uint32_t _audioSampleRate;
    uint8_t _audioChannels;
    uint8_t _audioSubframeSize;
    uint8_t _audioBitResolution;

    IOUSBHostInterface *_hidIface;
    dispatch_queue_t _hidQueue;
    dispatch_source_t _infoFrameTimer;
    BOOL _enableInfoFramePoll;
    uint8_t _lastInfoFrameStatus;
    uint8_t _lastInfoFramePacket[FC_ELGATO_INFOFRAME_BYTES];
    BOOL _hasPublishedInfoFrame;
    NSUInteger _consecutiveHidErrors;

    dispatch_queue_t _controlQueue;
    dispatch_source_t _controlSource;
    dispatch_semaphore_t _done;
    _Atomic BOOL _stopped;
}

- (int)runWithOptions:(NSDictionary *)opts;
@end

@implementation USBStreamSession

- (void)sendEvent:(FCIPCEventMessage)evt {
    if (_sockFD < 0) return;
    // Non-blocking send so a slow UI never stalls USB completions.
    (void)send(_sockFD, &evt, sizeof(evt), MSG_DONTWAIT);
}

- (void)writeStatusMessage:(NSString *)msg {
    if (!_shm) return;
    const char *utf8 = msg.UTF8String ?: "";
    strncpy(_shm->status_message, utf8, sizeof(_shm->status_message) - 1);
    _shm->status_message[sizeof(_shm->status_message) - 1] = '\0';
}

- (void)requestStop {
    BOOL expected = NO;
    if (atomic_compare_exchange_strong(&_stopped, &expected, YES)) {
        if (_shm) {
            __atomic_store_n(&_shm->stop_requested, 1u, __ATOMIC_RELEASE);
        }
        dispatch_semaphore_signal(_done);
    }
}

- (void)submitBulkSlot:(NSUInteger)slot {
    if (atomic_load(&_stopped)) return;
    NSError *error = nil;
    dispatch_group_enter(_videoPending);
    BOOL ok = [_videoPipe enqueueIORequestWithData:_bulkBuffers[slot]
                                 completionTimeout:2.0
                                             error:&error
                                 completionHandler:^(IOReturn status, NSUInteger transferred) {
        @autoreleasepool {
            if (!atomic_load(&self->_stopped)) {
                self->_completed[slot] = (BulkCompletion){
                    .bytes = transferred,
                    .status = status,
                    .ready = YES
                };
                [self consumeBulkCompletions];
            }
            dispatch_group_leave(self->_videoPending);
        }
    }];
    if (!ok) {
        dispatch_group_leave(_videoPending);
        NSString *msg = [NSString stringWithFormat:@"Bulk enqueue failed: %@", error.localizedDescription];
        fprintf(stderr, "%s\n", msg.UTF8String);
        [self writeStatusMessage:msg];
        [self sendEvent:(FCIPCEventMessage){ .type = FC_IPC_EVT_ERROR, .slot_or_status = (uint32_t)error.code }];
        [self requestStop];
    }
}

- (void)consumeBulkCompletions {
    while (!atomic_load(&_stopped) && _completed[_ringHead].ready) {
        NSUInteger slot = _ringHead;
        BulkCompletion item = _completed[slot];
        _completed[slot].ready = NO;
        _ringHead = (_ringHead + 1) % kBulkReadsInFlight;

        if (item.status != kIOReturnSuccess) {
            if (item.status == kIOReturnAborted && atomic_load(&_stopped)) {
                return;
            }
            NSString *msg = [NSString stringWithFormat:@"USB bulk read status=0x%08x", item.status];
            fprintf(stderr, "%s\n", msg.UTF8String);
            [self writeStatusMessage:msg];
            [self sendEvent:(FCIPCEventMessage){ .type = FC_IPC_EVT_ERROR, .slot_or_status = (uint32_t)item.status }];
            [self requestStop];
            return;
        }

        if (item.bytes > 0) {
            uint32_t videoSlot = (uint32_t)(_frameSequence % _shm->slot_count);
            uint8_t *dest = _videoBase + (size_t)videoSlot * (size_t)_shm->slot_stride;
            FCUVCFrameMetadata meta;
            const uint8_t *bytes = (const uint8_t *)_bulkBuffers[slot].bytes;

            if (fc_uvc_assembler_append(&_assembler, bytes, item.bytes, dest, _frameBytes, &meta)) {
                uint64_t nowNs = monotonicNowNs();
                uint64_t seq = _frameSequence + 1;

                FCVideoSlotMeta *slotMeta = &_shm->video_slots[videoSlot];
                slotMeta->sequence = seq;
                slotMeta->host_time_ns = nowNs;
                slotMeta->bytes = (uint32_t)meta.length;
                slotMeta->pts = meta.pts;
                slotMeta->scr = meta.scr;
                slotMeta->sof = meta.sof;
                slotMeta->fid = meta.fid;
                slotMeta->flags = (uint8_t)((meta.has_pts ? 1u : 0u) | (meta.has_scr ? 2u : 0u));

                __atomic_store_n(&_shm->completed_frames, _assembler.completed_frames, __ATOMIC_RELEASE);
                __atomic_store_n(&_shm->rejected_frames, _assembler.rejected_frames, __ATOMIC_RELEASE);
                __atomic_store_n(&_shm->error_packets, _assembler.error_packets, __ATOMIC_RELEASE);
                __atomic_store_n(&_shm->invalid_headers, _assembler.invalid_headers, __ATOMIC_RELEASE);

                _frameSequence = seq;

                FCIPCEventMessage evt = {
                    .type = FC_IPC_EVT_VIDEO_FRAME,
                    .slot_or_status = videoSlot,
                    .sequence = seq,
                    .host_time_ns = nowNs,
                    .aux0 = (uint32_t)meta.length,
                    .aux1 = meta.pts
                };
                [self sendEvent:evt];
            }
        }

        [self submitBulkSlot:slot];
    }
}

- (size_t)writeAudioBytes:(const uint8_t *)pcm length:(NSUInteger)length {
    if (length == 0 || !_audioBase || _audioChannels == 0 || _audioSubframeSize == 0) {
        return 0;
    }
    size_t bytesPerFrame = (size_t)_audioChannels * (size_t)_audioSubframeSize;
    if (bytesPerFrame == 0) return 0;
    size_t frameCount = length / bytesPerFrame;
    if (frameCount == 0) return 0;

    uint32_t cap = _shm->audio_capacity_frames;
    uint64_t writeIdx = _audioWriteIndex;
    uint64_t readIdx = __atomic_load_n(&_shm->audio_read_frame_index, __ATOMIC_ACQUIRE);

    if (writeIdx >= readIdx && (writeIdx - readIdx) + frameCount > cap) {
        __atomic_fetch_add(&_shm->audio_overruns, 1u, __ATOMIC_RELAXED);
        return 0;
    }

    for (size_t i = 0; i < frameCount; ++i) {
        uint32_t slot = (uint32_t)((writeIdx + i) % cap);
        float *dst = _audioBase + (size_t)slot * FC_SHM_AUDIO_CHANNELS;
        const uint8_t *srcFrame = pcm + i * bytesPerFrame;
        for (uint32_t ch = 0; ch < FC_SHM_AUDIO_CHANNELS; ++ch) {
            uint32_t srcCh = (ch < _audioChannels) ? ch : 0;
            const uint8_t *s = srcFrame + (size_t)srcCh * _audioSubframeSize;
            float sample = 0.0f;
            if (_audioSubframeSize == 2) {
                int16_t v = (int16_t)((uint16_t)s[0] | ((uint16_t)s[1] << 8));
                sample = (float)v / 32768.0f;
            } else if (_audioSubframeSize == 3) {
                int32_t v = (int32_t)((uint32_t)s[0] | ((uint32_t)s[1] << 8) | ((uint32_t)s[2] << 16));
                if (v & 0x00800000) v |= (int32_t)0xFF000000;
                sample = (float)v / 8388608.0f;
            } else if (_audioSubframeSize == 4) {
                if (_audioBitResolution == 24) {
                    int32_t v = (int32_t)readLE32(s);
                    sample = (float)v / 2147483648.0f;
                } else {
                    float f = 0.0f;
                    memcpy(&f, s, sizeof(float));
                    sample = f;
                }
            }
            dst[ch] = sample;
        }
    }

    _audioWriteIndex = writeIdx + frameCount;
    __atomic_store_n(&_shm->audio_write_frame_index, _audioWriteIndex, __ATOMIC_RELEASE);
    return frameCount;
}

- (void)submitIsoSlot:(NSUInteger)slot {
    if (atomic_load(&_stopped) || !_audioPipe) return;
    uint32_t packetSize = _config.audio.max_packet_size;
    NSMutableData *dataBuf = _isoBuffers[slot];
    NSMutableData *txBuf = _isoTxLists[slot];
    IOUSBHostIsochronousTransaction *tx = (IOUSBHostIsochronousTransaction *)txBuf.mutableBytes;
    for (NSUInteger i = 0; i < kIsoFramesPerRequest; ++i) {
        tx[i].status = kIOReturnInvalid;
        tx[i].requestCount = packetSize;
        tx[i].offset = (uint32_t)(i * packetSize);
        tx[i].completeCount = 0;
        tx[i].timeStamp = 0;
        tx[i].options = IOUSBHostIsochronousTransactionOptionsNone;
    }
    uint64_t firstFrame = _audioFrameCursor;
    _audioFrameCursor += kIsoFramesPerRequest;

    NSError *error = nil;
    dispatch_group_enter(_audioPending);
    BOOL ok = [_audioPipe enqueueIORequestWithData:dataBuf
                                   transactionList:tx
                              transactionListCount:kIsoFramesPerRequest
                                  firstFrameNumber:firstFrame
                                           options:IOUSBHostIsochronousTransferOptionsNone
                                             error:&error
                                 completionHandler:^(IOReturn status, IOUSBHostIsochronousTransaction *completedTx) {
        @autoreleasepool {
            if (!atomic_load(&self->_stopped)) {
                const uint8_t *base = (const uint8_t *)dataBuf.bytes;
                size_t totalFrames = 0;
                for (NSUInteger i = 0; i < kIsoFramesPerRequest; ++i) {
                    if (completedTx[i].status == kIOReturnSuccess && completedTx[i].completeCount > 0) {
                        totalFrames += [self writeAudioBytes:base + completedTx[i].offset length:completedTx[i].completeCount];
                    }
                }
                if (totalFrames > 0) {
                    FCIPCEventMessage evt = {
                        .type = FC_IPC_EVT_AUDIO_CHUNK,
                        .slot_or_status = 0,
                        .sequence = self->_audioWriteIndex,
                        .host_time_ns = monotonicNowNs(),
                        .aux0 = (uint32_t)totalFrames,
                        .aux1 = self->_audioSampleRate
                    };
                    [self sendEvent:evt];
                }
                if (status != kIOReturnAborted) {
                    [self submitIsoSlot:slot];
                }
            }
            dispatch_group_leave(self->_audioPending);
        }
    }];
    if (!ok) {
        dispatch_group_leave(_audioPending);
        fprintf(stderr, "Audio iso enqueue failed: %s\n", error.localizedDescription.UTF8String);
    }
}

- (void)startAudioIfAvailable {
    if (!_config.audio.present) {
        _shm->audio_active = 0;
        _shm->audio_status_code = -1;
        return;
    }
    if (_config.audio.is_uac2) {
        fprintf(stderr, "UAC2 audio streaming not yet implemented; video will continue without USB audio.\n");
        _shm->audio_active = 0;
        _shm->audio_status_code = -2;
        return;
    }
    if (_config.audio.max_packet_size == 0 || _config.audio.endpoint_address == 0) {
        _shm->audio_active = 0;
        _shm->audio_status_code = -3;
        return;
    }

    NSError *error = nil;
    io_service_t svc = findInterface(_card, _config.audio.streaming_interface, 1, 2);
    if (!svc) {
        fprintf(stderr, "AudioStreaming interface %u not found\n", _config.audio.streaming_interface);
        _shm->audio_active = 0;
        _shm->audio_status_code = -4;
        return;
    }
    _audioQueue = dispatch_queue_create(
        "fastcapture.usb.audio",
        dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0)
    );
    _audioIface = [[IOUSBHostInterface alloc] initWithIOService:svc
                                                        options:IOUSBHostObjectInitOptionsNone
                                                          queue:_audioQueue
                                                          error:&error
                                                interestHandler:nil];
    IOObjectRelease(svc);
    if (!_audioIface) {
        fprintf(stderr, "Audio interface open failed: %s\n", error.localizedDescription.UTF8String);
        _shm->audio_active = 0;
        _shm->audio_status_code = (int32_t)(error.code ?: -5);
        return;
    }
    if (![_audioIface selectAlternateSetting:_config.audio.alt_setting error:&error]) {
        fprintf(stderr, "Audio selectAlternateSetting(%u) failed: %s\n",
                _config.audio.alt_setting, error.localizedDescription.UTF8String);
        [_audioIface destroy];
        _audioIface = nil;
        _shm->audio_active = 0;
        _shm->audio_status_code = (int32_t)(error.code ?: -6);
        return;
    }

    _audioPipe = [_audioIface copyPipeWithAddress:_config.audio.endpoint_address error:&error];
    if (!_audioPipe) {
        fprintf(stderr, "Audio copyPipeWithAddress(0x%02x) failed: %s\n",
                _config.audio.endpoint_address, error.localizedDescription.UTF8String);
        [_audioIface destroy];
        _audioIface = nil;
        _shm->audio_active = 0;
        _shm->audio_status_code = (int32_t)(error.code ?: -7);
        return;
    }

    _audioChannels = _config.audio.channels > 0 ? _config.audio.channels : 2;
    _audioSubframeSize = _config.audio.subframe_size > 0 ? _config.audio.subframe_size : 2;
    _audioBitResolution = _config.audio.bit_resolution > 0 ? _config.audio.bit_resolution : 16;
    _audioSampleRate = 48000;
    if (_config.audio.sample_rate_count > 0) {
        uint32_t picked = _config.audio.sample_rates[0];
        for (uint8_t i = 0; i < _config.audio.sample_rate_count; ++i) {
            if (_config.audio.sample_rates[i] == 48000) {
                picked = 48000;
                break;
            }
        }
        _audioSampleRate = picked;
    }

    _shm->audio_sample_rate = _audioSampleRate;
    _shm->audio_channels = FC_SHM_AUDIO_CHANNELS;
    _shm->audio_bits_per_sample = _audioBitResolution;
    _shm->audio_active = 1;
    _shm->audio_status_code = 0;

    _audioPending = dispatch_group_create();
    _isoBuffers = [NSMutableArray arrayWithCapacity:kIsoRequestsInFlight];
    _isoTxLists = [NSMutableArray arrayWithCapacity:kIsoRequestsInFlight];
    NSUInteger bufBytes = (NSUInteger)_config.audio.max_packet_size * kIsoFramesPerRequest;
    NSUInteger txBytes = sizeof(IOUSBHostIsochronousTransaction) * kIsoFramesPerRequest;
    for (NSUInteger i = 0; i < kIsoRequestsInFlight; ++i) {
        NSMutableData *buf = [_audioIface ioDataWithCapacity:bufBytes error:&error];
        NSMutableData *tx = [_audioIface ioDataWithCapacity:txBytes error:&error];
        if (!buf || !tx) {
            fprintf(stderr, "Audio ioData allocation failed: %s\n", error.localizedDescription.UTF8String);
            _shm->audio_active = 0;
            _shm->audio_status_code = -8;
            return;
        }
        [_isoBuffers addObject:buf];
        [_isoTxLists addObject:tx];
    }

    uint64_t currentFrame = [_audioIface frameNumberWithTime:NULL];
    _audioFrameCursor = currentFrame + 4;
    dispatch_async(_audioQueue, ^{
        for (NSUInteger i = 0; i < kIsoRequestsInFlight && !atomic_load(&self->_stopped); ++i) {
            [self submitIsoSlot:i];
        }
    });
    fprintf(stderr, "Audio iso active: iface=%u alt=%u ep=0x%02x %uHz %uch %ubit pkt=%u\n",
            _config.audio.streaming_interface, _config.audio.alt_setting,
            _config.audio.endpoint_address, _audioSampleRate, _audioChannels,
            _audioBitResolution, _config.audio.max_packet_size);
}

- (void)pollInfoFrameForceNotify:(BOOL)force timeout:(NSTimeInterval)timeout {
    if (!_hidIface || atomic_load(&_stopped)) return;

    FCHDMIHDRInfoFrame info;
    BOOL transportOK = NO;
    NSError *err = nil;
    FCHDMIInfoFrameStatus status = elgatoReadHDRInfoFrameOnInterface(
        _hidIface,
        _config.hid_interface,
        timeout,
        &info,
        &transportOK,
        &err
    );

    if (!transportOK) {
        ++_consecutiveHidErrors;
        if (_consecutiveHidErrors == 1) {
            fprintf(stderr, "HID InfoFrame poll error: %s\n", err.localizedDescription.UTF8String ?: "unknown");
        }
        if (_consecutiveHidErrors >= 5 && _infoFrameTimer) {
            fprintf(stderr, "Disabling live InfoFrame polling after %lu consecutive HID errors; video/audio unaffected.\n",
                    (unsigned long)_consecutiveHidErrors);
            dispatch_source_cancel(_infoFrameTimer);
            _infoFrameTimer = nil;
        }
        return;
    }
    _consecutiveHidErrors = 0;

    uint8_t shmState = 0;
    if (status == FC_HDMI_INFOFRAME_VALID) shmState = 1;
    else if (status == FC_HDMI_INFOFRAME_ABSENT_SDR) shmState = 2;

    BOOL changed = !_hasPublishedInfoFrame ||
                   shmState != _lastInfoFrameStatus ||
                   memcmp(info.raw_packet, _lastInfoFramePacket, FC_ELGATO_INFOFRAME_BYTES) != 0;

    if (force || changed) {
        _hasPublishedInfoFrame = YES;
        _lastInfoFrameStatus = shmState;
        memcpy(_lastInfoFramePacket, info.raw_packet, FC_ELGATO_INFOFRAME_BYTES);

        const char *label = (shmState == 1) ? "VALID" : (shmState == 2) ? "ABSENT_SDR" : "INVALID";
        fprintf(stderr, "HDMI DR InfoFrame [%s] eotf=%u metaID=%u:", label, info.eotf, info.metadata_id);
        for (int i = 0; i < FC_ELGATO_INFOFRAME_BYTES; ++i) {
            fprintf(stderr, " %02x", info.raw_packet[i]);
        }
        fputc('\n', stderr);

        memcpy(_shm->infoframe_bytes, info.raw_packet, FC_ELGATO_INFOFRAME_BYTES);
        __atomic_store_n(&_shm->infoframe_valid, shmState, __ATOMIC_RELEASE);

        [self sendEvent:(FCIPCEventMessage){
            .type = FC_IPC_EVT_INFOFRAME_UPDATE,
            .slot_or_status = shmState,
            .host_time_ns = monotonicNowNs(),
            .aux0 = info.eotf,
            .aux1 = info.metadata_id
        }];
    }
}

- (void)startInfoFramePolling {
    if (!_enableInfoFramePoll || !_hidIface || !_hidQueue || _infoFrameTimer) return;
    _infoFrameTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, _hidQueue);
    dispatch_source_set_timer(
        _infoFrameTimer,
        dispatch_time(DISPATCH_TIME_NOW, 500 * NSEC_PER_MSEC),
        500 * NSEC_PER_MSEC,
        100 * NSEC_PER_MSEC
    );
    __weak USBStreamSession *weakSelf = self;
    dispatch_source_set_event_handler(_infoFrameTimer, ^{
        USBStreamSession *strongSelf = weakSelf;
        if (!strongSelf || atomic_load(&strongSelf->_stopped)) return;
        [strongSelf pollInfoFrameForceNotify:NO timeout:0.5];
    });
    dispatch_resume(_infoFrameTimer);
}

- (void)handleControlMessage:(FCIPCControlMessage)cmd {
    switch (cmd.type) {
        case FC_IPC_CMD_STOP:
            [self requestStop];
            break;
        case FC_IPC_CMD_SET_TONEMAP:
            if (_hidIface && _hidQueue) {
                BOOL enable = (cmd.value != 0);
                dispatch_async(_hidQueue, ^{
                    if (atomic_load(&self->_stopped) || !self->_hidIface) return;
                    NSError *err = nil;
                    if (elgatoSetToneMappingOnInterface(self->_hidIface, self->_config.hid_interface, enable, &err)) {
                        self->_shm->tonemap_command_sent = 1;
                        self->_shm->tonemap_enabled_state = enable ? 1 : 0;
                        self->_toneMapWasSentOff = !enable;
                    }
                });
            }
            break;
        case FC_IPC_CMD_POLL_INFOFRAME:
            if (_hidIface && _hidQueue) {
                dispatch_async(_hidQueue, ^{
                    if (atomic_load(&self->_stopped) || !self->_hidIface) return;
                    [self pollInfoFrameForceNotify:YES timeout:0.5];
                });
            }
            break;
        default:
            break;
    }
}

- (void)startControlListener {
    _controlQueue = dispatch_queue_create("fastcapture.usb.control", DISPATCH_QUEUE_SERIAL);
    _controlSource = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ, (uintptr_t)_sockFD, 0, _controlQueue);
    __weak USBStreamSession *weakSelf = self;
    dispatch_source_set_event_handler(_controlSource, ^{
        USBStreamSession *strongSelf = weakSelf;
        if (!strongSelf) return;
        FCIPCControlMessage cmd;
        ssize_t n = recv(strongSelf->_sockFD, &cmd, sizeof(cmd), 0);
        if (n <= 0) {
            if (n < 0 && (errno == EAGAIN || errno == EINTR)) {
                return;
            }
            fprintf(stderr, "Control socket closed (EOF/disconnect); stopping helper.\n");
            [strongSelf requestStop];
            return;
        }
        if ((size_t)n == sizeof(cmd)) {
            [strongSelf handleControlMessage:cmd];
        }
    });
    dispatch_resume(_controlSource);
}

- (int)connectSocket:(NSString *)path {
    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) {
        perror("socket");
        return -1;
    }
    struct sockaddr_un addr;
    memset(&addr, 0, sizeof(addr));
    addr.sun_family = AF_UNIX;
    const char *cpath = path.UTF8String;
    if (!cpath || strlen(cpath) >= sizeof(addr.sun_path)) {
        fprintf(stderr, "Socket path too long\n");
        close(fd);
        return -1;
    }
    strncpy(addr.sun_path, cpath, sizeof(addr.sun_path) - 1);
    if (connect(fd, (struct sockaddr *)&addr, sizeof(addr)) != 0) {
        perror("connect");
        close(fd);
        return -1;
    }
    return fd;
}

- (int)runWithOptions:(NSDictionary *)opts {
    _sockFD = -1;
    _shm = MAP_FAILED;
    _card = IO_OBJECT_NULL;
    _done = dispatch_semaphore_create(0);
    _restoreToneMapOnExit = [opts[@"restoreToneMap"] boolValue];

    NSString *socketPath = opts[@"socket"];
    NSString *shmName = opts[@"shm"];
    uint64_t registryID = strtoull([opts[@"registryID"] UTF8String], NULL, 0);
    uint8_t requestedFormat = (uint8_t)[opts[@"formatIndex"] unsignedIntValue];
    uint8_t requestedFrame = (uint8_t)[opts[@"frameIndex"] unsignedIntValue];
    uint32_t requestedInterval = [opts[@"interval"] unsignedIntValue];
    NSString *tonemapMode = opts[@"tonemap"] ?: @"off";
    NSNumber *expectedVID = opts[@"vendorID"];
    NSNumber *expectedPID = opts[@"productID"];

    // 1. Connect control socket
    _sockFD = [self connectSocket:socketPath];
    if (_sockFD < 0) {
        return 10;
    }

    // 2. Open caller-created POSIX shared memory (no O_CREAT, no ftruncate)
    int shmFD = shm_open(shmName.UTF8String, O_RDWR, 0);
    if (shmFD < 0) {
        perror("shm_open");
        close(_sockFD);
        return 11;
    }
    struct stat st;
    if (fstat(shmFD, &st) != 0 || st.st_size < (off_t)sizeof(FCSharedMemoryHeader)) {
        fprintf(stderr, "Invalid shared memory size\n");
        close(shmFD);
        close(_sockFD);
        return 12;
    }
    _shmSize = (size_t)st.st_size;
    _shm = (FCSharedMemoryHeader *)mmap(NULL, _shmSize, PROT_READ | PROT_WRITE, MAP_SHARED, shmFD, 0);
    close(shmFD);
    if (_shm == MAP_FAILED) {
        perror("mmap");
        close(_sockFD);
        return 13;
    }
    if (_shm->magic != FC_IPC_MAGIC || _shm->version != FC_IPC_VERSION) {
        fprintf(stderr, "Shared memory magic/version mismatch\n");
        munmap(_shm, _shmSize);
        close(_sockFD);
        return 14;
    }

    uint64_t minSize = fc_shm_total_size(_shm->slot_count, _shm->slot_stride);
    if (_shmSize < minSize || _shm->slot_count == 0 || _shm->slot_count > FC_SHM_VIDEO_SLOTS) {
        fprintf(stderr, "Shared memory layout invalid (size=%zu need=%llu)\n", _shmSize, (unsigned long long)minSize);
        munmap(_shm, _shmSize);
        close(_sockFD);
        return 15;
    }
    _videoBase = (uint8_t *)_shm + _shm->video_offset;
    _audioBase = (float *)((uint8_t *)_shm + _shm->audio_offset);

    [self startControlListener];

    int exitCode = 0;
    NSError *error = nil;
    @try {
        // 3. Locate exact IOUSBHostDevice by registryID
        _card = findDeviceByRegistryID(registryID, expectedVID, expectedPID);
        if (!_card) {
            [self writeStatusMessage:@"Target USB device not found for registryID"];
            [self sendEvent:(FCIPCEventMessage){ .type = FC_IPC_EVT_ERROR, .slot_or_status = 16 }];
            return 16;
        }
        uint32_t vid = [registryNumber(_card, CFSTR("idVendor")) unsignedIntValue];
        uint32_t pid = [registryNumber(_card, CFSTR("idProduct")) unsignedIntValue];
        _isElgatoHD60X = (vid == FC_ELGATO_VID && pid == FC_ELGATO_HD60X_PID);

        // 4. Open exclusively with DeviceCapture and configure without matching default drivers
        _device = [[IOUSBHostDevice alloc] initWithIOService:_card
                                                     options:IOUSBHostObjectInitOptionsDeviceCapture
                                                       queue:nil
                                                       error:&error
                                             interestHandler:nil];
        if (!_device) {
            NSString *msg = [NSString stringWithFormat:@"DeviceCapture failed (admin privileges required): %@",
                             error.localizedDescription ?: @"unknown"];
            [self writeStatusMessage:msg];
            [self sendEvent:(FCIPCEventMessage){ .type = FC_IPC_EVT_ERROR, .slot_or_status = (uint32_t)(error.code ?: 17) }];
            return 17;
        }
        if (![_device configureWithValue:1 matchInterfaces:NO error:&error]) {
            NSString *msg = [NSString stringWithFormat:@"configureWithValue(1, matchInterfaces:NO) failed: %@",
                             error.localizedDescription ?: @"unknown"];
            [self writeStatusMessage:msg];
            [self sendEvent:(FCIPCEventMessage){ .type = FC_IPC_EVT_ERROR, .slot_or_status = (uint32_t)(error.code ?: 18) }];
            return 18;
        }

        // 5. Dynamically parse configuration descriptor
        const IOUSBConfigurationDescriptor *cfg = _device.configurationDescriptor;
        if (!cfg || !fc_parse_usb_config_descriptor((const uint8_t *)cfg, cfg->wTotalLength, &_config)) {
            [self writeStatusMessage:@"Failed to parse USB configuration descriptor"];
            [self sendEvent:(FCIPCEventMessage){ .type = FC_IPC_EVT_ERROR, .slot_or_status = 19 }];
            return 19;
        }

        const FCUVCFormatDescriptor *fmtDesc = fc_find_uvc_format(&_config, requestedFormat);
        const FCUVCFrameDescriptor *frameDesc = fc_find_uvc_frame(fmtDesc, requestedFrame);
        if (!fmtDesc || !frameDesc || !_config.has_video_streaming || _config.video_endpoint_address == 0) {
            [self writeStatusMessage:@"Requested UVC format/frame index not found in USB descriptors"];
            [self sendEvent:(FCIPCEventMessage){ .type = FC_IPC_EVT_ERROR, .slot_or_status = 20 }];
            return 20;
        }
        _frameBytes = fc_uvc_expected_frame_bytes(fmtDesc->kind, frameDesc->width, frameDesc->height, fmtDesc->bits_per_pixel);
        if (_frameBytes == 0 || _frameBytes > _shm->slot_stride) {
            NSString *msg = [NSString stringWithFormat:@"Frame size %lu exceeds shm slot stride %u",
                             (unsigned long)_frameBytes, _shm->slot_stride];
            [self writeStatusMessage:msg];
            [self sendEvent:(FCIPCEventMessage){ .type = FC_IPC_EVT_ERROR, .slot_or_status = 21 }];
            return 21;
        }

        // 6. Open persistent Elgato HID interface, set tone mapping, and read initial InfoFrame (BEFORE UVC PROBE/COMMIT)
        _enableInfoFramePoll = (opts[@"noInfoFramePoll"] == nil) || ![opts[@"noInfoFramePoll"] boolValue];
        if (_isElgatoHD60X && _config.has_hid) {
            io_service_t hidSvc = findInterface(_card, _config.hid_interface, 3, 0);
            if (!hidSvc) {
                [self writeStatusMessage:@"Elgato HID interface unavailable"];
                [self sendEvent:(FCIPCEventMessage){ .type = FC_IPC_EVT_ERROR, .slot_or_status = 22 }];
                return 22;
            }
            _hidQueue = dispatch_queue_create(
                "fastcapture.usb.hid",
                dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0)
            );
            _hidIface = [[IOUSBHostInterface alloc] initWithIOService:hidSvc
                                                              options:IOUSBHostObjectInitOptionsNone
                                                                queue:_hidQueue
                                                                error:&error
                                                      interestHandler:nil];
            IOObjectRelease(hidSvc);
            if (!_hidIface) {
                NSString *msg = [NSString stringWithFormat:@"Elgato HID interface open failed: %@",
                                 error.localizedDescription ?: @"unknown"];
                [self writeStatusMessage:msg];
                [self sendEvent:(FCIPCEventMessage){ .type = FC_IPC_EVT_ERROR, .slot_or_status = 22 }];
                return 22;
            }

            if ([tonemapMode isEqualToString:@"off"] || [tonemapMode isEqualToString:@"on"]) {
                BOOL enable = [tonemapMode isEqualToString:@"on"];
                if (!elgatoSetToneMappingOnInterface(_hidIface, _config.hid_interface, enable, &error)) {
                    NSString *msg = [NSString stringWithFormat:@"Elgato HID tone mapping command failed: %@",
                                     error.localizedDescription ?: @"short transfer"];
                    [self writeStatusMessage:msg];
                    [self sendEvent:(FCIPCEventMessage){ .type = FC_IPC_EVT_ERROR, .slot_or_status = 22 }];
                    return 22;
                }
                _shm->tonemap_command_sent = 1;
                _shm->tonemap_enabled_state = enable ? 1 : 0;
                _toneMapWasSentOff = !enable;
            }
            dispatch_sync(_hidQueue, ^{
                [self pollInfoFrameForceNotify:YES timeout:2.0];
            });
            if (![tonemapMode isEqualToString:@"leave"]) {
                usleep(350000); // Allow HDMI pipeline to settle after toggling tone mapping
            }
        }

        // 7. Open VideoStreaming interface & negotiate UVC PROBE/COMMIT
        io_service_t vsSvc = findInterface(_card, _config.video_streaming_interface, 14, 2);
        if (!vsSvc) {
            [self writeStatusMessage:@"VideoStreaming interface unavailable"];
            [self sendEvent:(FCIPCEventMessage){ .type = FC_IPC_EVT_ERROR, .slot_or_status = 23 }];
            return 23;
        }
        _videoQueue = dispatch_queue_create(
            "fastcapture.usb.video",
            dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0)
        );
        _vs = [[IOUSBHostInterface alloc] initWithIOService:vsSvc
                                                    options:IOUSBHostObjectInitOptionsNone
                                                      queue:_videoQueue
                                                      error:&error
                                            interestHandler:nil];
        IOObjectRelease(vsSvc);
        if (!_vs) {
            NSString *msg = [NSString stringWithFormat:@"VS interface open failed: %@", error.localizedDescription];
            [self writeStatusMessage:msg];
            [self sendEvent:(FCIPCEventMessage){ .type = FC_IPC_EVT_ERROR, .slot_or_status = 24 }];
            return 24;
        }
        _videoPipe = [_vs copyPipeWithAddress:_config.video_endpoint_address error:&error];
        if (!_videoPipe) {
            NSString *msg = [NSString stringWithFormat:@"VS pipe 0x%02x open failed: %@",
                             _config.video_endpoint_address, error.localizedDescription];
            [self writeStatusMessage:msg];
            [self sendEvent:(FCIPCEventMessage){ .type = FC_IPC_EVT_ERROR, .slot_or_status = 25 }];
            return 25;
        }

        // UVC 1.1 uses 34-byte probe; never send GET_LEN (stalls HD60 X).
        NSUInteger probeLen = (_config.bcd_uvc >= 0x0110) ? 34 : 26;
        NSMutableData *probe = [NSMutableData dataWithLength:probeLen];
        uint8_t *p = (uint8_t *)probe.mutableBytes;
        p[0] = 1; // bmHint = dwFrameInterval fixed
        p[2] = requestedFormat;
        p[3] = requestedFrame;
        writeLE32(p + 4, requestedInterval);

        if (!sendVSControl(_vs, _config.video_streaming_interface, 0x01, 1, probe, &error)) {
            if (probe.length == 34) {
                probe.length = 26;
                if (!sendVSControl(_vs, _config.video_streaming_interface, 0x01, 1, probe, &error)) {
                    [self writeStatusMessage:@"UVC SET_CUR(PROBE) failed"];
                    [self sendEvent:(FCIPCEventMessage){ .type = FC_IPC_EVT_ERROR, .slot_or_status = 26 }];
                    return 26;
                }
            } else {
                [self writeStatusMessage:@"UVC SET_CUR(PROBE) failed"];
                [self sendEvent:(FCIPCEventMessage){ .type = FC_IPC_EVT_ERROR, .slot_or_status = 26 }];
                return 26;
            }
        }
        if (!sendVSControl(_vs, _config.video_streaming_interface, 0x81, 1, probe, &error)) {
            [self writeStatusMessage:@"UVC GET_CUR(PROBE) failed"];
            [self sendEvent:(FCIPCEventMessage){ .type = FC_IPC_EVT_ERROR, .slot_or_status = 27 }];
            return 27;
        }
        p = (uint8_t *)probe.mutableBytes;
        uint8_t negFmt = p[2];
        uint8_t negFrame = p[3];
        uint32_t negInterval = readLE32(p + 4);
        uint32_t negFrameBytes = readLE32(p + 18);
        uint32_t negPayload = readLE32(p + 22);
        uint32_t negClockHz = (probe.length >= 30) ? readLE32(p + 26) : 0;

        fprintf(stderr, "PROBE format=%u frame=%u interval=%u frameBytes=%u payload=%u clockHz=%u\n",
                negFmt, negFrame, negInterval, negFrameBytes, negPayload, negClockHz);

        if (negFmt != requestedFormat || negFrame != requestedFrame || negInterval != requestedInterval ||
            (negFrameBytes != 0 && negFrameBytes != _frameBytes) ||
            negPayload < 12 || negPayload > 8u * 1024u * 1024u) {
            NSString *msg = [NSString stringWithFormat:@"UVC negotiation mismatch: fmt=%u frame=%u interval=%u payload=%u",
                             negFmt, negFrame, negInterval, negPayload];
            [self writeStatusMessage:msg];
            [self sendEvent:(FCIPCEventMessage){ .type = FC_IPC_EVT_ERROR, .slot_or_status = 28 }];
            return 28;
        }

        if (!sendVSControl(_vs, _config.video_streaming_interface, 0x01, 2, probe, &error)) {
            [self writeStatusMessage:@"UVC SET_CUR(COMMIT) failed"];
            [self sendEvent:(FCIPCEventMessage){ .type = FC_IPC_EVT_ERROR, .slot_or_status = 29 }];
            return 29;
        }

        // Populate negotiated metadata in shm header
        _payloadSize = negPayload;
        _shm->width = frameDesc->width;
        _shm->height = frameDesc->height;
        _shm->frame_bytes = (uint32_t)_frameBytes;
        _shm->pixel_format_fourcc = (fmtDesc->kind == FC_UVC_PIXFMT_P010) ? 'x420'
                                  : (fmtDesc->kind == FC_UVC_PIXFMT_NV12) ? '420v'
                                  : 'yuvs';
        _shm->negotiated_format_index = negFmt;
        _shm->negotiated_frame_index = negFrame;
        _shm->negotiated_interval = negInterval;
        _shm->uvc_clock_hz = negClockHz;
        _shm->uvc_payload_size = negPayload;
        _shm->bcd_uvc = _config.bcd_uvc;

        // 8. Allocate 128 async bulk buffers (never modify .length!)
        _bulkBuffers = [NSMutableArray arrayWithCapacity:kBulkReadsInFlight];
        for (NSUInteger i = 0; i < kBulkReadsInFlight; ++i) {
            NSMutableData *buf = [_vs ioDataWithCapacity:_payloadSize error:&error];
            if (!buf || buf.length != _payloadSize) {
                [self writeStatusMessage:@"Failed to allocate IOUSBHost bulk buffer"];
                [self sendEvent:(FCIPCEventMessage){ .type = FC_IPC_EVT_ERROR, .slot_or_status = 30 }];
                return 30;
            }
            [_bulkBuffers addObject:buf];
        }
        fc_uvc_assembler_reset(&_assembler);
        _videoPending = dispatch_group_create();

        // 9. Start optional UAC isochronous audio streaming (non-fatal if unsupported)
        [self startAudioIfAvailable];

        // 10. Notify app we're READY
        [self sendEvent:(FCIPCEventMessage){
            .type = FC_IPC_EVT_READY,
            .slot_or_status = 0,
            .host_time_ns = monotonicNowNs(),
            .aux0 = (uint32_t)_frameBytes,
            .aux1 = negInterval
        }];

        // 11. Kick off bulk reads & live HDMI InfoFrame polling
        dispatch_sync(_videoQueue, ^{
            for (NSUInteger i = 0; i < kBulkReadsInFlight && !atomic_load(&self->_stopped); ++i) {
                [self submitBulkSlot:i];
            }
        });
        [self startInfoFramePolling];

        // Wait until STOP command, pipe error, or parent disconnect
        dispatch_semaphore_wait(_done, DISPATCH_TIME_FOREVER);
    } @finally {
        atomic_store(&_stopped, YES);
        if (_controlSource) {
            dispatch_source_cancel(_controlSource);
            _controlSource = nil;
        }
        if (_infoFrameTimer) {
            dispatch_source_cancel(_infoFrameTimer);
            _infoFrameTimer = nil;
        }
        if (_hidQueue) {
            dispatch_sync(_hidQueue, ^{});
        }
        // Abort pipes synchronously OFF their interface queues
        NSError *abortErr = nil;
        if (_videoPipe) {
            [_videoPipe abortWithOption:IOUSBHostAbortOptionSynchronous error:&abortErr];
        }
        if (_audioPipe) {
            [_audioPipe abortWithOption:IOUSBHostAbortOptionSynchronous error:&abortErr];
        }
        if (_videoPending) {
            dispatch_group_wait(_videoPending, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC));
        }
        if (_audioPending) {
            dispatch_group_wait(_audioPending, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC));
        }
        if (_restoreToneMapOnExit && _toneMapWasSentOff && _hidIface) {
            NSError *restoreErr = nil;
            elgatoSetToneMappingOnInterface(_hidIface, _config.hid_interface, YES, &restoreErr);
        }
        if (_hidIface) {
            [_hidIface destroy];
            _hidIface = nil;
        }
        if (_audioIface) {
            [_audioIface destroy];
            _audioIface = nil;
        }
        if (_vs) {
            [_vs destroy];
            _vs = nil;
        }
        if (_device) {
            [_device destroy];
            _device = nil;
        }
        if (_card) {
            IOObjectRelease(_card);
            _card = IO_OBJECT_NULL;
        }
        [self sendEvent:(FCIPCEventMessage){ .type = FC_IPC_EVT_STOPPED, .slot_or_status = (uint32_t)exitCode }];
        if (_shm != MAP_FAILED) {
            munmap(_shm, _shmSize);
            _shm = MAP_FAILED;
        }
        if (_sockFD >= 0) {
            close(_sockFD);
            _sockFD = -1;
        }
    }

    return exitCode;
}

@end

static USBStreamSession *gActiveSession = nil;

static void handleSignal(int sig) {
    (void)sig;
    if (gActiveSession) {
        [gActiveSession requestStop];
    }
}

int main(int argc, const char **argv) {
    @autoreleasepool {
        signal(SIGPIPE, SIG_IGN);
        if (argc == 2 && strcmp(argv[1], "--check-root") == 0) {
            return geteuid() == 0 ? 0 : 1;
        }
        if (argc == 2 && strcmp(argv[1], "--probe") == 0) {
            return runProbe();
        }
        if (argc >= 2 && strcmp(argv[1], "--stream") == 0) {
            NSMutableDictionary *opts = [NSMutableDictionary dictionary];
            for (int i = 2; i < argc; ++i) {
                NSString *arg = @(argv[i]);
                if ([arg isEqualToString:@"--restore-tonemap-on-exit"]) {
                    opts[@"restoreToneMap"] = @YES;
                } else if ([arg isEqualToString:@"--no-infoframe-poll"]) {
                    opts[@"noInfoFramePoll"] = @YES;
                } else if (i + 1 < argc) {
                    NSString *val = @(argv[++i]);
                    if ([arg isEqualToString:@"--registry-id"]) opts[@"registryID"] = val;
                    else if ([arg isEqualToString:@"--socket"]) opts[@"socket"] = val;
                    else if ([arg isEqualToString:@"--shm"]) opts[@"shm"] = val;
                    else if ([arg isEqualToString:@"--format-index"]) opts[@"formatIndex"] = @([val intValue]);
                    else if ([arg isEqualToString:@"--frame-index"]) opts[@"frameIndex"] = @([val intValue]);
                    else if ([arg isEqualToString:@"--interval"]) opts[@"interval"] = @((uint32_t)strtoul(val.UTF8String, NULL, 10));
                    else if ([arg isEqualToString:@"--tonemap"]) opts[@"tonemap"] = val;
                    else if ([arg isEqualToString:@"--vendor-id"]) opts[@"vendorID"] = @((uint32_t)strtoul(val.UTF8String, NULL, 0));
                    else if ([arg isEqualToString:@"--product-id"]) opts[@"productID"] = @((uint32_t)strtoul(val.UTF8String, NULL, 0));
                }
            }
            if (!opts[@"socket"] || !opts[@"shm"] || !opts[@"registryID"] ||
                !opts[@"formatIndex"] || !opts[@"frameIndex"] || !opts[@"interval"]) {
                fprintf(stderr, "Missing required --stream arguments\n");
                return 2;
            }
            USBStreamSession *session = [USBStreamSession new];
            gActiveSession = session;
            signal(SIGTERM, handleSignal);
            signal(SIGINT, handleSignal);
            return [session runWithOptions:opts];
        }
        fprintf(stderr, "Usage: FastCaptureUSBHelper --probe | --stream --registry-id HEX --socket PATH --shm NAME --format-index N --frame-index N --interval 100NS [--tonemap off|on|leave] [--restore-tonemap-on-exit]\n");
        return 1;
    }
}
