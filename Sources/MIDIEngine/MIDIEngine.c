#include "MIDIEngine.h"
#include <mach/mach_time.h>
#include <stdatomic.h>

typedef struct {
    _Atomic uint64_t channels[16];
    _Atomic uint64_t last;
    _Atomic uint64_t clock;
    _Atomic uint64_t cc;
    _Atomic uint64_t latency;
    _Atomic int64_t timingOffset;
    _Atomic int64_t timingMin;
    _Atomic int64_t timingMax;
    _Atomic uint64_t jitter;
} Meter;

typedef struct {
    Meter meter;
    _Atomic uint64_t activity;
    _Atomic uint64_t inputLists;
    _Atomic uint64_t total;
    _Atomic uint64_t count;
    _Atomic uint64_t errors;
    _Atomic unsigned revision;
    _Atomic unsigned ingressSlot;
    _Atomic uint64_t routes[RouterFanout];
    _Atomic uint64_t pulses[RouterFanout];
    _Atomic uint64_t cableActivity[RouterFanout];
} Source;

static Source sources[RouterCapacity];
static Meter networkMeters[RouterNetworkCapacity];
static Meter networkArrival[RouterNetworkCapacity];
static Meter outputMeters[RouterCapacity];
static const unsigned widths[16] = {1,1,1,2,2,4,1,1,2,2,2,3,3,4,4,4};

static void resetMeter(Meter *meter) {
    atomic_store_explicit(&meter->last, 0, memory_order_relaxed);
    for (unsigned i = 0; i < 16; i++) atomic_store_explicit(&meter->channels[i], 0, memory_order_relaxed);
    atomic_store_explicit(&meter->clock, 0, memory_order_relaxed);
    atomic_store_explicit(&meter->cc, 0, memory_order_relaxed);
    atomic_store_explicit(&meter->latency, 0, memory_order_relaxed);
    atomic_store_explicit(&meter->timingOffset, 0, memory_order_relaxed);
    atomic_store_explicit(&meter->timingMin, INT64_MAX, memory_order_relaxed);
    atomic_store_explicit(&meter->timingMax, INT64_MIN, memory_order_relaxed);
    atomic_store_explicit(&meter->jitter, 0, memory_order_relaxed);
}

static void recordTiming(Meter *meter, int64_t offset, uint64_t now) {
    int64_t previous = atomic_exchange_explicit(&meter->timingOffset, offset, memory_order_relaxed);
    if (atomic_load_explicit(&meter->last, memory_order_relaxed)) {
        double change = (double)offset - (double)previous;
        if (change < 0) change = -change;
        uint64_t old = atomic_load_explicit(&meter->jitter, memory_order_relaxed);
        atomic_store_explicit(&meter->jitter, (uint64_t)((15.0 * old + change) / 16.0), memory_order_relaxed);
    }
    int64_t min = atomic_load_explicit(&meter->timingMin, memory_order_relaxed);
    while (offset < min && !atomic_compare_exchange_weak_explicit(
        &meter->timingMin, &min, offset, memory_order_relaxed, memory_order_relaxed)) {}
    int64_t max = atomic_load_explicit(&meter->timingMax, memory_order_relaxed);
    while (offset > max && !atomic_compare_exchange_weak_explicit(
        &meter->timingMax, &max, offset, memory_order_relaxed, memory_order_relaxed)) {}
    atomic_store_explicit(&meter->last, now, memory_order_release);
}

static unsigned observe(Meter *meter, const MIDIEventList *events, uint64_t now) {
    if (!events->numPackets) return 0;
    unsigned pulses = 0;
    uint64_t timestamp = 0;
    unsigned channels = 0;
    bool clock = false, cc = false;
    const MIDIEventPacket *packet = events->packet;
    for (unsigned p = 0; p < events->numPackets; p++, packet = MIDIEventPacketNext(packet)) {
        timestamp = packet->timeStamp;
        for (unsigned i = 0; i < packet->wordCount;) {
            uint32_t word = packet->words[i];
            unsigned type = word >> 28;
            unsigned status = (word >> 16) & 255;
            if (type == 2 || type == 4) {
                channels |= 1u << (status & 15);
                unsigned command = status >> 4;
                cc |= command == 11;
                pulses += command == 8 || command == 9 || command == 11;
            } else if (type == 1 && status == 0xF8) {
                clock = true;
            }
            i += widths[type];
        }
    }
    if (!meter) return pulses;
    while (channels) {
        unsigned index = __builtin_ctz(channels);
        atomic_store_explicit(&meter->channels[index], now, memory_order_relaxed);
        channels &= channels - 1;
    }
    // Zero timestamps request immediate delivery.
    bool early = timestamp > now;
    uint64_t difference = early ? timestamp - now : now - timestamp;
    int64_t offset = (int64_t)(difference > INT64_MAX ? INT64_MAX : difference);
    recordTiming(meter, !timestamp ? 0 : early ? -offset : offset, now);
    if (clock) atomic_store_explicit(&meter->clock, now, memory_order_relaxed);
    if (cc) atomic_store_explicit(&meter->cc, now, memory_order_relaxed);
    return pulses;
}
static MIDIPortRef input, output;
static _Atomic uint64_t networkLast[RouterNetworkCapacity], networkLists[RouterNetworkCapacity], networkSent[RouterNetworkCapacity];
typedef struct {
    _Atomic uint64_t failures[4];
    _Atomic uint64_t lastLoss;
    _Atomic uint64_t lastSent;
    _Atomic int controlError;
    _Atomic int midiError;
    _Atomic unsigned lastLossKind;
} Delivery;

static _Atomic uint64_t ingress[RouterNetworkCapacity][NetworkIngressStageCount];
static _Atomic uint64_t lastNetworkPacket[RouterNetworkCapacity];
static _Atomic uint64_t lastNetworkCoreMIDI[RouterNetworkCapacity];

uint64_t routerNetworkLastCoreMIDI(unsigned slot) {
    return atomic_load_explicit(&lastNetworkCoreMIDI[slot], memory_order_relaxed);
}

uint64_t routerNetworkLastPacket(unsigned slot) {
    return atomic_load_explicit(&lastNetworkPacket[slot], memory_order_relaxed);
}

void routerNetworkResetIngress(unsigned slot) {
    atomic_store_explicit(&lastNetworkPacket[slot], 0, memory_order_relaxed);
    atomic_store_explicit(&lastNetworkCoreMIDI[slot], 0, memory_order_relaxed);
    for (unsigned stage = 0; stage < NetworkIngressStageCount; stage++)
        atomic_store_explicit(&ingress[slot][stage], 0, memory_order_relaxed);
}

void routerNetworkObserved(unsigned slot, unsigned stage) {
    _Atomic uint64_t *stamp = &ingress[slot][stage];
    if (stage == NetworkFirstPacket)
        atomic_store_explicit(&lastNetworkPacket[slot], mach_absolute_time(), memory_order_relaxed);
    if (stage == NetworkFirstCoreMIDI)
        atomic_store_explicit(&lastNetworkCoreMIDI[slot], mach_absolute_time(), memory_order_relaxed);
    if (!atomic_load_explicit(stamp, memory_order_relaxed)) {
        uint64_t unset = 0;
        atomic_compare_exchange_strong_explicit(stamp, &unset, mach_absolute_time(),
                                                memory_order_relaxed, memory_order_relaxed);
    }
}

uint64_t routerNetworkFirstObserved(unsigned slot, unsigned stage) {
    return atomic_load_explicit(&ingress[slot][stage], memory_order_relaxed);
}

static Delivery deliveries[RouterNetworkCapacity];

void routerNetworkRecordFailure(unsigned slot, unsigned kind, int error) {
    Delivery *delivery = &deliveries[slot];
    if (kind == NetworkControlFailure) {
        atomic_store_explicit(&delivery->controlError, error, memory_order_relaxed);
    } else {
        if (kind == NetworkMIDIFailure) atomic_store_explicit(&delivery->midiError, error, memory_order_relaxed);
        atomic_store_explicit(&delivery->lastLossKind, kind, memory_order_relaxed);
        atomic_store_explicit(&delivery->lastLoss, mach_absolute_time(), memory_order_release);
    }
    atomic_fetch_add_explicit(&delivery->failures[kind], 1, memory_order_relaxed);
}

RouterNetworkDelivery routerNetworkDelivery(unsigned slot) {
    Delivery *delivery = &deliveries[slot];
    RouterNetworkDelivery result = {0};
    result.lastLoss = atomic_load_explicit(&delivery->lastLoss, memory_order_acquire);
    result.lastSent = atomic_load_explicit(&delivery->lastSent, memory_order_relaxed);
    result.controlFailures = atomic_load_explicit(&delivery->failures[NetworkControlFailure], memory_order_relaxed);
    result.midiFailures = atomic_load_explicit(&delivery->failures[NetworkMIDIFailure], memory_order_relaxed);
    result.noPeerDrops = atomic_load_explicit(&delivery->failures[NetworkNoPeer], memory_order_relaxed);
    result.queueDrops = atomic_load_explicit(&delivery->failures[NetworkQueueFull], memory_order_relaxed);
    result.sent = atomic_load_explicit(&networkSent[slot], memory_order_relaxed);
    result.controlError = atomic_load_explicit(&delivery->controlError, memory_order_relaxed);
    result.midiError = atomic_load_explicit(&delivery->midiError, memory_order_relaxed);
    result.lastLossKind = atomic_load_explicit(&delivery->lastLossKind, memory_order_relaxed);
    return result;
}

static MIDIEndpointRef appInput;
static MIDIClientRef client;
static mach_timebase_info_data_t timebase;

static OSStatus sendTracked(MIDIEndpointRef endpoint, const MIDIEventList *events,
                            unsigned slot, uint64_t start, bool publish, unsigned *pulses, bool *forwarded) {
    OSStatus status = publish ? MIDIReceivedEventList(endpoint, events) : MIDISendEventList(output, endpoint, events);
    if (!status && events->numPackets) {
        *forwarded = true;
        Meter *meter = slot > 0 && slot <= RouterCapacity ? &outputMeters[slot - 1] : NULL;
        uint64_t now = mach_absolute_time();
        *pulses += observe(meter, events, now);
        if (meter) atomic_store_explicit(&meter->latency, now > start ? now - start : 1, memory_order_relaxed);
    }
    return status;
}

void routerBindNetworkIngress(unsigned sourceSlot, unsigned networkSlot) {
    atomic_store_explicit(&sources[sourceSlot].ingressSlot, networkSlot + 1, memory_order_relaxed);
}

static void forward(const MIDIEventList *events, unsigned slot) {
    Source *source = &sources[slot];
    uint64_t start = mach_absolute_time();
    if (!events->numPackets) return;
    atomic_store_explicit(&source->activity, start, memory_order_relaxed);
    atomic_fetch_add_explicit(&source->inputLists, 1, memory_order_relaxed);
    observe(&source->meter, events, start);
    unsigned ingressSlot = atomic_load_explicit(&source->ingressSlot, memory_order_relaxed);
    if (ingressSlot) {
        routerNetworkObserved(ingressSlot - 1, NetworkFirstCoreMIDI);
        if (atomic_load_explicit(&source->meter.clock, memory_order_relaxed) == start)
            routerNetworkObserved(ingressSlot - 1, NetworkFirstCoreMIDIClock);
    }
    uint64_t routes[RouterFanout];
    // Pick up a complete routing edit before sending to any destination.
    bool ready = false;
    unsigned revision = 0;
    for (unsigned attempt = 0; attempt < 3 && !ready; attempt++) {
        revision = atomic_load(&source->revision);
        if (revision & 1) continue;
        for (unsigned edge = 0; edge < RouterFanout; edge++)
            routes[edge] = atomic_load(&source->routes[edge]);
        ready = revision == atomic_load(&source->revision);
    }
    if (!ready) {
        atomic_fetch_add_explicit(&source->errors, 1, memory_order_relaxed);
        return;
    }
    bool sent = false;
    for (unsigned edge = 0; edge < RouterFanout; edge++) {
        uint64_t route = routes[edge];
        MIDIEndpointRef endpoint = (MIDIEndpointRef)route;
        if (!endpoint) continue;
        unsigned flags = (route >> 32) & 255;
        bool publish = (flags & PublishVirtualSource) != 0;
        flags &= ~PublishVirtualSource;
        int transpose = (int8_t)(route >> 40);
        unsigned channel = (route >> 48) & 255;
        unsigned meter = (route >> 56) & 255;
        OSStatus status = noErr;
        unsigned pulses = 0;
        bool forwarded = false;
        if (!flags && !transpose && !channel) {
            status = sendTracked(endpoint, events, meter, start, publish, &pulses, &forwarded);
            sent = true;
        } else {
            const MIDIEventPacket *packet = events->packet;
            for (unsigned p = 0; p < events->numPackets; p++, packet = MIDIEventPacketNext(packet)) {
                MIDIEventList filtered;
                MIDIEventPacket *tail = MIDIEventListInit(&filtered, events->protocol);
                for (unsigned i = 0; i < packet->wordCount;) {
                    uint32_t words[4];
                    words[0] = packet->words[i];
                    unsigned type = words[0] >> 28;
                    unsigned width = widths[type];
                    if (width > packet->wordCount - i) break;
                    for (unsigned w = 1; w < width; w++) words[w] = packet->words[i + w];
                    i += width;
                    unsigned statusByte = (words[0] >> 16) & 255;
                    unsigned command = statusByte >> 4;
                    bool voice = type == 2 || type == 4;
                    bool cc = voice && command == 11;
                    bool timing = type == 1 && (statusByte == 0xF1 || statusByte == 0xF2 ||
                        statusByte == 0xF8 || statusByte == 0xFA || statusByte == 0xFB || statusByte == 0xFC);
                    if (((flags & CCOnly) && !cc) || ((flags & DropTime) && timing) ||
                        ((flags & DropControl) && cc)) continue;
                    if (voice && channel)
                        words[0] = (words[0] & ~0x000F0000u) | ((channel - 1) << 16);
                    if (voice && (command == 8 || command == 9 || command == 10) && transpose) {
                        int note = ((words[0] >> 8) & 127) + transpose;
                        if (note < 0 || note > 127) continue;
                        words[0] = (words[0] & ~0x00007F00u) | ((unsigned)note << 8);
                    }
                    MIDIEventPacket *next = MIDIEventListAdd(&filtered, sizeof filtered, tail,
                                                            packet->timeStamp, width, words);
                    if (!next) {
                        OSStatus partial = sendTracked(endpoint, &filtered, meter, start, publish, &pulses, &forwarded);
                        if (partial) status = partial;
                        sent = true;
                        tail = MIDIEventListInit(&filtered, events->protocol);
                        next = MIDIEventListAdd(&filtered, sizeof filtered, tail, packet->timeStamp, width, words);
                    }
                    tail = next;
                }
                if (filtered.numPackets) {
                    OSStatus partial = sendTracked(endpoint, &filtered, meter, start, publish, &pulses, &forwarded);
                    if (partial) status = partial;
                    sent = true;
                }
            }
        }
        if (forwarded && revision == atomic_load_explicit(&source->revision, memory_order_relaxed)) {
            atomic_store_explicit(&source->cableActivity[edge], start, memory_order_relaxed);
            if (pulses) atomic_fetch_add_explicit(&source->pulses[edge], pulses, memory_order_relaxed);
        }
        if (status) atomic_fetch_add_explicit(&source->errors, 1, memory_order_relaxed);
    }
    if (sent) {
        uint64_t elapsed = mach_absolute_time() - start;
        atomic_store_explicit(&source->meter.latency, elapsed ? elapsed : 1, memory_order_relaxed);
        atomic_fetch_add_explicit(&source->total, elapsed, memory_order_relaxed);
        atomic_fetch_add_explicit(&source->count, 1, memory_order_release);
    }
}

OSStatus routerStart(void) {
    mach_timebase_info(&timebase);
    OSStatus status = MIDIClientCreateWithBlock(CFSTR("MIDI Router"), &client, NULL);
    if (status) return status;
    status = MIDIOutputPortCreate(client, CFSTR("Forward"), &output);
    if (!status) status = MIDIInputPortCreateWithProtocol(client, CFSTR("Monitor"),
        kMIDIProtocol_2_0, &input, ^(const MIDIEventList *events, void *context) {
            forward(events, (unsigned)(uintptr_t)context);
        });
    if (!status) status = MIDIDestinationCreateWithProtocol(client,
        CFSTR("MIDI Router In"), kMIDIProtocol_2_0, &appInput,
        ^(const MIDIEventList *events, void *context) { forward(events, 0); });
    if (status) {
        MIDIClientDispose(client);
    } else {
        // Preserve Playback's port assignment and the graph's locked endpoint.
        MIDIObjectSetIntegerProperty(appInput, kMIDIPropertyUniqueID, 0x4E4D5249);
    }
    return status;
}

MIDIEndpointRef routerAppInput(void) { return appInput; }

OSStatus routerConnect(unsigned slot, MIDIEndpointRef endpoint) {
    atomic_store_explicit(&sources[slot].ingressSlot, 0, memory_order_relaxed);
    resetMeter(&sources[slot].meter);
    atomic_store_explicit(&sources[slot].activity, 0, memory_order_relaxed);
    atomic_store_explicit(&sources[slot].inputLists, 0, memory_order_relaxed);
    return MIDIPortConnectSource(input, endpoint, (void *)(uintptr_t)slot);
}

void routerDisconnect(MIDIEndpointRef endpoint) {
    MIDIPortDisconnectSource(input, endpoint);
}

void routerSetRoutes(unsigned slot, const RouterRoute *routes, unsigned count) {
    Source *source = &sources[slot];
    atomic_fetch_add(&source->revision, 1);
    for (unsigned edge = 0; edge < RouterFanout; edge++) {
        uint64_t packed = 0;
        if (edge < count) {
            RouterRoute route = routes[edge];
            packed = route.destination | ((uint64_t)route.flags << 32) |
                ((uint64_t)(uint8_t)route.transpose << 40) | ((uint64_t)route.channel << 48) | ((uint64_t)route.meter << 56);
        }
        atomic_store(&source->routes[edge], packed);
    }
    atomic_fetch_add(&source->revision, 1);
}

uint64_t routerCableActivity(unsigned slot, unsigned edge) {
    return atomic_load_explicit(&sources[slot].cableActivity[edge], memory_order_relaxed);
}

uint64_t routerCablePulses(unsigned slot, unsigned edge) {
    return atomic_load_explicit(&sources[slot].pulses[edge], memory_order_relaxed);
}

uint64_t routerActivity(unsigned slot) {
    return atomic_load_explicit(&sources[slot].activity, memory_order_relaxed);
}

uint64_t routerTicks(void) { return mach_absolute_time(); }

double routerMilliseconds(uint64_t ticks) {
    return (double)ticks * timebase.numer / timebase.denom / 1000000.0;
}

void routerRead(unsigned slot, uint64_t *total, uint64_t *count, uint64_t *errors) {
    *count = atomic_load_explicit(&sources[slot].count, memory_order_acquire);
    *total = atomic_load_explicit(&sources[slot].total, memory_order_relaxed);
    *errors = atomic_load_explicit(&sources[slot].errors, memory_order_relaxed);
}

OSStatus routerNetworkPorts(CFStringRef name, int32_t baseID, unsigned slot, MIDIEndpointRef *source,
                            MIDIEndpointRef *destination,
                            void (^send)(uint32_t word, uint64_t timestamp)) {
    resetMeter(&networkMeters[slot]);
    routerNetworkResetIngress(slot);
    Delivery *delivery = &deliveries[slot];
    for (unsigned kind = 0; kind < 4; kind++) atomic_store(&delivery->failures[kind], 0);
    atomic_store(&delivery->lastLoss, 0);
    atomic_store(&delivery->lastSent, 0);
    atomic_store(&delivery->controlError, 0);
    atomic_store(&delivery->midiError, 0);
    atomic_store(&delivery->lastLossKind, 0);
    atomic_store_explicit(&networkLast[slot], 0, memory_order_relaxed);
    atomic_store_explicit(&networkLists[slot], 0, memory_order_relaxed);
    atomic_store_explicit(&networkSent[slot], 0, memory_order_relaxed);
    OSStatus status = MIDISourceCreateWithProtocol(client, name, kMIDIProtocol_1_0, source);
    if (status) return status;
    status = MIDIDestinationCreateWithProtocol(client, name, kMIDIProtocol_1_0, destination,
        ^(const MIDIEventList *events, void *context) {
            if (!events->numPackets) return;
            uint64_t now = mach_absolute_time();
            atomic_store_explicit(&networkLast[slot], now, memory_order_relaxed);
            observe(&networkMeters[slot], events, now);
            atomic_fetch_add_explicit(&networkLists[slot], 1, memory_order_relaxed);
            const MIDIEventPacket *packet = events->packet;
            for (unsigned p = 0; p < events->numPackets; p++, packet = MIDIEventPacketNext(packet)) {
                    for (unsigned i = 0; i < packet->wordCount;) {
                    uint32_t word = packet->words[i];
                    unsigned type = word >> 28;
                    if (type == 1 || type == 2) send(word, packet->timeStamp);
                    i += widths[type];
                }
            }
        });
    if (!status) status = MIDIObjectSetIntegerProperty(*source, kMIDIPropertyUniqueID, baseID);
    if (!status) status = MIDIObjectSetIntegerProperty(*destination, kMIDIPropertyUniqueID, baseID + 1);
    if (status) {
        if (*destination) MIDIEndpointDispose(*destination);
        MIDIEndpointDispose(*source);
        *source = 0;
        *destination = 0;
    }
    return status;
}

void routerNetworkReceive(MIDIEndpointRef source, uint32_t word, uint64_t timestamp) {
    MIDIEventList list;
    MIDIEventPacket *packet = MIDIEventListInit(&list, kMIDIProtocol_1_0);
    MIDIEventListAdd(&list, sizeof list, packet, timestamp, 1, &word);
    MIDIReceivedEventList(source, &list);
}

uint64_t routerInputLists(unsigned slot) {
    return atomic_load_explicit(&sources[slot].inputLists, memory_order_relaxed);
}

void routerNetworkActivity(unsigned slot, uint64_t *last, uint64_t *lists, uint64_t *sent) {
    *last = atomic_load_explicit(&networkLast[slot], memory_order_relaxed);
    *lists = atomic_load_explicit(&networkLists[slot], memory_order_relaxed);
    *sent = atomic_load_explicit(&networkSent[slot], memory_order_relaxed);
}

void routerNetworkMarkSent(unsigned slot, uint64_t elapsed) {
    atomic_store_explicit(&deliveries[slot].lastSent, mach_absolute_time(), memory_order_relaxed);
    atomic_store_explicit(&networkMeters[slot].latency, elapsed ? elapsed : 1, memory_order_relaxed);
    atomic_fetch_add_explicit(&networkSent[slot], 1, memory_order_relaxed);
}


static void readTiming(Meter *meter, RouterMeter *result) {
    result->last = atomic_load_explicit(&meter->last, memory_order_acquire);
    result->timingOffset = atomic_load_explicit(&meter->timingOffset, memory_order_relaxed);
    result->timingMin = atomic_exchange_explicit(&meter->timingMin, INT64_MAX, memory_order_relaxed);
    result->timingMax = atomic_exchange_explicit(&meter->timingMax, INT64_MIN, memory_order_relaxed);
    result->jitter = atomic_load_explicit(&meter->jitter, memory_order_relaxed);
}

void routerRecordNetworkArrival(unsigned slot, int64_t offset, uint64_t now) { recordTiming(&networkArrival[slot], offset, now); }
void routerResetNetworkArrival(unsigned slot) { resetMeter(&networkArrival[slot]); }

RouterMeter routerReadNetworkArrival(unsigned slot) {
    RouterMeter result = {0};
    readTiming(&networkArrival[slot], &result);
    return result;
}

static RouterMeter readMeter(Meter *meter, uint64_t cutoff) {
    RouterMeter result = {0};
    for (unsigned i = 0; i < 16; i++) {
        uint64_t stamp = atomic_load_explicit(&meter->channels[i], memory_order_relaxed);
        if (stamp != 0 && stamp >= cutoff) result.channels |= 1u << i;
    }
    readTiming(meter, &result);
    result.clock = atomic_load_explicit(&meter->clock, memory_order_relaxed);
    result.cc = atomic_load_explicit(&meter->cc, memory_order_relaxed);
    result.latency = atomic_load_explicit(&meter->latency, memory_order_relaxed);
    return result;
}

RouterMeter routerReadNetworkMeter(unsigned slot, uint64_t cutoff) {
    return readMeter(&networkMeters[slot], cutoff);
}

RouterMeter routerReadMeter(unsigned slot, uint64_t cutoff) {
    Meter *meter = slot < RouterCapacity ? &sources[slot].meter : &outputMeters[slot - RouterCapacity - 1];
    return readMeter(meter, cutoff);
}

void routerResetOutputMeter(unsigned slot) {
    if (slot > 0 && slot <= RouterCapacity) resetMeter(&outputMeters[slot - 1]);
}


OSStatus routerVirtualPorts(CFStringRef appInputName, CFStringRef appOutputName, int32_t baseID,
                            unsigned slot, MIDIEndpointRef *appInput, MIDIEndpointRef *appOutput) {
    resetMeter(&sources[slot].meter);
    atomic_store_explicit(&sources[slot].activity, 0, memory_order_relaxed);
    atomic_store_explicit(&sources[slot].inputLists, 0, memory_order_relaxed);
    atomic_store_explicit(&sources[slot].total, 0, memory_order_relaxed);
    atomic_store_explicit(&sources[slot].count, 0, memory_order_relaxed);
    atomic_store_explicit(&sources[slot].errors, 0, memory_order_relaxed);
    OSStatus status = MIDISourceCreateWithProtocol(client, appOutputName, kMIDIProtocol_2_0, appOutput);
    if (status) return status;
    status = MIDIDestinationCreateWithProtocol(client, appInputName, kMIDIProtocol_2_0, appInput,
        ^(const MIDIEventList *list, void *context) { forward(list, slot); });
    if (!status) status = MIDIObjectSetIntegerProperty(*appInput, kMIDIPropertyUniqueID, baseID);
    if (!status) status = MIDIObjectSetIntegerProperty(*appOutput, kMIDIPropertyUniqueID, baseID + 1);
    if (status) {
        if (*appInput) MIDIEndpointDispose(*appInput);
        MIDIEndpointDispose(*appOutput);
        *appInput = 0;
        *appOutput = 0;
    }
    return status;
}
