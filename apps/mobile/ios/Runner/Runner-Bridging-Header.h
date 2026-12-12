#import "GeneratedPluginRegistrant.h"
#include <stddef.h>
#include <stdint.h>

typedef uint32_t (*AnvilCapabilitiesCallback)(void *context);
typedef int32_t (*AnvilInvokeCallback)(
    void *context,
    const char *operation,
    uint64_t argument,
    const uint8_t *bytes,
    size_t length,
    const char *text);
typedef intptr_t (*AnvilLoadCallback)(
    void *context,
    uint8_t *buffer,
    size_t capacity);
typedef void (*AnvilReleaseCallback)(void *context);

typedef struct {
    void *context;
    AnvilCapabilitiesCallback capabilities;
    AnvilInvokeCallback invoke;
    AnvilLoadCallback load_identity;
    AnvilLoadCallback load_contacts;
    AnvilReleaseCallback release;
} AnvilPlatformCallbacks;

int32_t anvil_attach_platform(void *session, const AnvilPlatformCallbacks *callbacks);
void anvil_detach_platform(void *session);
int32_t anvil_submit_platform_event(void *session, const char *json);
int32_t anvil_submit_audio(
    void *session,
    const int16_t *samples,
    size_t sample_count,
    uint32_t sample_rate_hz,
    uint8_t channels,
    uint32_t timestamp);
