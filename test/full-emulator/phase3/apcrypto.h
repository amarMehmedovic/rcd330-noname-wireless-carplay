/* EMULATOR TEST ONLY. Small self-contained AES-128 (encrypt direction, CTR mode) and SHA-512 for
 * apclient. Written for this project from FIPS-197 and FIPS 180-4; no third-party code.
 * apclient -S runs the FIPS test vectors. */
#ifndef APCRYPTO_H
#define APCRYPTO_H
#include <stddef.h>
#include <stdint.h>

typedef struct { uint64_t h[8]; uint8_t buf[128]; size_t n; uint64_t total; } sha512_ctx;
void sha512_init(sha512_ctx *c);
void sha512_update(sha512_ctx *c, const void *p, size_t len);
void sha512_final(sha512_ctx *c, uint8_t out[64]);
void sha512(const void *p, size_t len, uint8_t out[64]);

typedef struct { uint8_t rk[176]; } aes128_ctx;
void aes128_init(aes128_ctx *c, const uint8_t key[16]);
void aes128_encrypt_block(const aes128_ctx *c, const uint8_t in[16], uint8_t out[16]);

/* CTR: 128-bit big-endian counter starting at iv; the keystream continues across calls
 * (a partial block left over from one call is used by the next). */
typedef struct { aes128_ctx aes; uint8_t ctr[16]; uint8_t ks[16]; unsigned used; } aes_ctr_ctx;
void aes_ctr_init(aes_ctr_ctx *c, const uint8_t key[16], const uint8_t iv[16]);
void aes_ctr_xor(aes_ctr_ctx *c, uint8_t *buf, size_t len);

int apcrypto_selftest(void (*say)(const char *fmt, ...));
#endif
