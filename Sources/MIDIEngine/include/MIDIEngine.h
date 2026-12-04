#include <CoreMIDI/CoreMIDI.h>

enum { RouterCapacity = 128, RouterFanout = 64, RouterNetworkCapacity = 32 };
enum { DropTime = 1, DropControl = 2, CCOnly = 4 };

OSStatus routerStart(void);
MIDIEndpointRef routerAppInput(void);
OSStatus routerConnect(unsigned slot, MIDIEndpointRef endpoint);
void routerDisconnect(MIDIEndpointRef endpoint);
typedef struct {
    MIDIEndpointRef destination;
    unsigned flags;
    int transpose;
    unsigned channel;
    unsigned meter;
} RouterRoute;

void routerSetRoutes(unsigned slot, const RouterRoute *routes, unsigned count);
uint64_t routerActivity(unsigned slot);
uint64_t routerCableActivity(unsigned slot, unsigned edge);
uint64_t routerCablePulses(unsigned slot, unsigned edge);
uint64_t routerTicks(void);
double routerMilliseconds(uint64_t ticks);
void routerRead(unsigned slot, uint64_t *total, uint64_t *count, uint64_t *errors);

OSStatus routerNetworkPorts(CFStringRef name, int32_t baseID, unsigned networkSlot, MIDIEndpointRef *source,
                            MIDIEndpointRef *destination,
                            void (^send)(uint32_t word, uint64_t timestamp));
void routerNetworkReceive(MIDIEndpointRef source, uint32_t word, uint64_t timestamp);

uint64_t routerInputLists(unsigned slot);
void routerNetworkActivity(unsigned slot, uint64_t *last, uint64_t *lists, uint64_t *sent);
void routerNetworkMarkSent(unsigned slot, uint64_t elapsed);

typedef struct {
    uint16_t channels;
    uint64_t last;
    uint64_t clock;
    uint64_t cc;
    uint64_t latency;
    int64_t timingOffset;
    int64_t timingMin;
    int64_t timingMax;
    uint64_t jitter;
} RouterMeter;

RouterMeter routerReadMeter(unsigned slot, uint64_t cutoff);
void routerResetOutputMeter(unsigned slot);

enum { PublishVirtualSource = 128 };
OSStatus routerVirtualPorts(CFStringRef appInputName, CFStringRef appOutputName, int32_t baseID,
                            unsigned slot, MIDIEndpointRef *appInput, MIDIEndpointRef *appOutput);

void routerRecordNetworkArrival(unsigned slot, int64_t offset, uint64_t now);
void routerResetNetworkArrival(unsigned slot);
RouterMeter routerReadNetworkArrival(unsigned slot);

RouterMeter routerReadNetworkMeter(unsigned slot, uint64_t cutoff);

uint64_t routerInterfaceLinkSpeed(unsigned index);

enum { NetworkControlFailure, NetworkMIDIFailure, NetworkNoPeer, NetworkQueueFull };
typedef struct {
    uint64_t controlFailures;
    uint64_t midiFailures;
    uint64_t noPeerDrops;
    uint64_t queueDrops;
    uint64_t sent;
    uint64_t lastLoss;
    uint64_t lastSent;
    int controlError;
    int midiError;
    unsigned lastLossKind;
} RouterNetworkDelivery;

void routerNetworkRecordFailure(unsigned slot, unsigned kind, int error);
RouterNetworkDelivery routerNetworkDelivery(unsigned slot);

enum { NetworkHandshake, NetworkFirstPacket, NetworkFirstEvent, NetworkFirstClock, NetworkFirstCoreMIDI, NetworkFirstCoreMIDIClock, NetworkIngressStageCount };
void routerNetworkResetIngress(unsigned slot);
void routerNetworkObserved(unsigned slot, unsigned stage);
uint64_t routerNetworkFirstObserved(unsigned slot, unsigned stage);
void routerBindNetworkIngress(unsigned sourceSlot, unsigned networkSlot);

uint64_t routerNetworkLastPacket(unsigned slot);
uint64_t routerNetworkLastCoreMIDI(unsigned slot);
