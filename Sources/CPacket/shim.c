#include "include/CPacket.h"
#include <sys/ioctl.h>

int beigebox_ioctl(int fd, unsigned long request, void *argument) {
    return ioctl(fd, request, argument);
}
