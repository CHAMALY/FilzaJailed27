/* Minimal libxpc declarations: the iOS SDK does not ship usr/include/xpc.
   Symbols are resolved from the host process at load time. */
#ifndef SHIM_XPC_H
#define SHIM_XPC_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

typedef struct _xpc_type_s *xpc_object_t;
typedef const struct _xpc_type_s *xpc_type_t;
typedef void (*xpc_handler_t)(xpc_object_t object);

extern xpc_object_t xpc_null_create(void);

#endif
