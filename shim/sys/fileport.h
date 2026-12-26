/* Minimal fileport declarations: private header, absent from the iOS SDK. */
#ifndef SHIM_SYS_FILEPORT_H
#define SHIM_SYS_FILEPORT_H

#include <mach/mach.h>

typedef mach_port_t fileport_t;

extern int fileport_makeport(int fd, fileport_t *port);
extern int fileport_makefd(fileport_t port);

#endif
