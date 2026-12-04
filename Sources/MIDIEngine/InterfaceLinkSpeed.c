#include "MIDIEngine.h"
#include <net/if.h>
#include <net/route.h>
#include <sys/socket.h>
#include <sys/sysctl.h>
#include <stdlib.h>
#include <string.h>

uint64_t routerInterfaceLinkSpeed(unsigned index) {
    if (!index || index > UINT16_MAX) return 0;
    int query[] = {CTL_NET, PF_ROUTE, 0, AF_UNSPEC, NET_RT_IFLIST2, (int)index};
    size_t length = 0;
    if (sysctl(query, 6, NULL, &length, NULL, 0) != 0 || !length) return 0;
    unsigned char *buffer = malloc(length);
    if (!buffer) return 0;

    uint64_t speed = 0;
    if (sysctl(query, 6, buffer, &length, NULL, 0) == 0) {
        for (size_t offset = 0; offset + 4 <= length;) {
            uint16_t size;
            memcpy(&size, buffer + offset, sizeof size);
            if (size < 4 || size > length - offset) break;
            if (buffer[offset + 3] == RTM_IFINFO2 && size >= sizeof(struct if_msghdr2)) {
                struct if_msghdr2 message;
                memcpy(&message, buffer + offset, sizeof message);
                if (message.ifm_index == index) {
                    speed = message.ifm_data.ifi_baudrate;
                    break;
                }
            }
            offset += size;
        }
    }
    free(buffer);
    return speed;
}
