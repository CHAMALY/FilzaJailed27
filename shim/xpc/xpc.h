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
typedef bool (^xpc_dictionary_applier_t)(const char *key, xpc_object_t value);

/* Type singletons live in libxpc of the host process. */
extern const struct _xpc_type_s _xpc_type_uint64;
extern const struct _xpc_type_s _xpc_type_string;
extern const struct _xpc_type_s _xpc_type_int64;
extern const struct _xpc_type_s _xpc_type_dictionary;

#define XPC_TYPE_UINT64 ((xpc_type_t)&_xpc_type_uint64)
#define XPC_TYPE_STRING ((xpc_type_t)&_xpc_type_string)
#define XPC_TYPE_INT64 ((xpc_type_t)&_xpc_type_int64)
#define XPC_TYPE_DICTIONARY ((xpc_type_t)&_xpc_type_dictionary)

extern xpc_object_t xpc_null_create(void);
extern xpc_object_t xpc_dictionary_create_empty(void);
extern void xpc_dictionary_set_uint64(xpc_object_t xdict, const char *key,
                                      uint64_t value);
extern bool xpc_dictionary_apply(xpc_object_t xdict,
                                 xpc_dictionary_applier_t applier);
extern xpc_type_t xpc_get_type(xpc_object_t object);
extern uint64_t xpc_uint64_get_value(xpc_object_t object);
extern void xpc_release(xpc_object_t object);

#endif
