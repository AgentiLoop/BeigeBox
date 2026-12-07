#ifndef BEIGEBOX_PACKET_H
#define BEIGEBOX_PACKET_H

/* ioctl(2) is variadic, and a variadic C function cannot be called from Swift.
   On Apple silicon the variadic arguments go on the stack, so the call has to
   be made from C; this is the whole of the shim. */
int beigebox_ioctl(int fd, unsigned long request, void *argument);

#endif
