#ifndef DUHCORD_CRYPTO_H
#define DUHCORD_CRYPTO_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct DuhcordCryptoHandle DuhcordCryptoHandle;

/**
 * Open or create an AEAD-encrypted Duhcord v4 crypto vault.
 * - vault_path_utf8: UTF-8 path to vault file, or NULL for in-memory session.
 * - master_key_32: pointer to exactly 32 secret key bytes (stored in Keychain).
 * - client_kind: 0 = Duhcord macOS, 1 = Companion.
 * - host_os: 0 = macOS, 1 = Windows, 2 = Linux, 255 = Other.
 * - err_out: optional output receiving an error string on NULL return (free via duhcord_crypto_free_string).
 */
DuhcordCryptoHandle *duhcord_crypto_open(
    const char *vault_path_utf8,
    const uint8_t *master_key_32,
    uint64_t user_id,
    uint8_t client_kind,
    uint8_t host_os,
    uint16_t features,
    char **err_out
);

/**
 * Execute a JSON RPC call against an open vault handle.
 * Returns a heap-allocated UTF-8 JSON response; caller must free with duhcord_crypto_free_string.
 */
char *duhcord_crypto_call(
    DuhcordCryptoHandle *handle,
    const char *request_json_utf8
);

/**
 * Execute a stateless, lock-free Reel v2 chunk crypto / carrier inspection JSON RPC call.
 * Returns a heap-allocated UTF-8 JSON response; caller must free with duhcord_crypto_free_string.
 */
char *duhcord_crypto_reel_call(const char *request_json_utf8);

/**
 * Free a string returned by duhcord_crypto_open, duhcord_crypto_call, or duhcord_crypto_reel_call.
 */
void duhcord_crypto_free_string(char *ptr);

/**
 * Close and zeroize an open handle.
 */
void duhcord_crypto_close(DuhcordCryptoHandle *handle);

#ifdef __cplusplus
}
#endif

#endif /* DUHCORD_CRYPTO_H */
