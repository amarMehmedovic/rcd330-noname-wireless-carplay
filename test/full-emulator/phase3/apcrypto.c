/* EMULATOR TEST ONLY. AES-128 (encrypt, CTR) and SHA-512 for apclient; see apcrypto.h.
 * Written for this project from FIPS-197 / FIPS 180-4. The SHA-512 constants were computed with exact
 * integer cube/square roots of the first primes; the AES S-box is computed at first use (GF(2^8)
 * inverse + affine map), so no tables were copied from anywhere. */
#include <string.h>
#include "apcrypto.h"

/* ---------------- SHA-512 ---------------- */
static const uint64_t K512[80] = {
    0x428a2f98d728ae22ULL, 0x7137449123ef65cdULL, 0xb5c0fbcfec4d3b2fULL, 0xe9b5dba58189dbbcULL,
    0x3956c25bf348b538ULL, 0x59f111f1b605d019ULL, 0x923f82a4af194f9bULL, 0xab1c5ed5da6d8118ULL,
    0xd807aa98a3030242ULL, 0x12835b0145706fbeULL, 0x243185be4ee4b28cULL, 0x550c7dc3d5ffb4e2ULL,
    0x72be5d74f27b896fULL, 0x80deb1fe3b1696b1ULL, 0x9bdc06a725c71235ULL, 0xc19bf174cf692694ULL,
    0xe49b69c19ef14ad2ULL, 0xefbe4786384f25e3ULL, 0x0fc19dc68b8cd5b5ULL, 0x240ca1cc77ac9c65ULL,
    0x2de92c6f592b0275ULL, 0x4a7484aa6ea6e483ULL, 0x5cb0a9dcbd41fbd4ULL, 0x76f988da831153b5ULL,
    0x983e5152ee66dfabULL, 0xa831c66d2db43210ULL, 0xb00327c898fb213fULL, 0xbf597fc7beef0ee4ULL,
    0xc6e00bf33da88fc2ULL, 0xd5a79147930aa725ULL, 0x06ca6351e003826fULL, 0x142929670a0e6e70ULL,
    0x27b70a8546d22ffcULL, 0x2e1b21385c26c926ULL, 0x4d2c6dfc5ac42aedULL, 0x53380d139d95b3dfULL,
    0x650a73548baf63deULL, 0x766a0abb3c77b2a8ULL, 0x81c2c92e47edaee6ULL, 0x92722c851482353bULL,
    0xa2bfe8a14cf10364ULL, 0xa81a664bbc423001ULL, 0xc24b8b70d0f89791ULL, 0xc76c51a30654be30ULL,
    0xd192e819d6ef5218ULL, 0xd69906245565a910ULL, 0xf40e35855771202aULL, 0x106aa07032bbd1b8ULL,
    0x19a4c116b8d2d0c8ULL, 0x1e376c085141ab53ULL, 0x2748774cdf8eeb99ULL, 0x34b0bcb5e19b48a8ULL,
    0x391c0cb3c5c95a63ULL, 0x4ed8aa4ae3418acbULL, 0x5b9cca4f7763e373ULL, 0x682e6ff3d6b2b8a3ULL,
    0x748f82ee5defb2fcULL, 0x78a5636f43172f60ULL, 0x84c87814a1f0ab72ULL, 0x8cc702081a6439ecULL,
    0x90befffa23631e28ULL, 0xa4506cebde82bde9ULL, 0xbef9a3f7b2c67915ULL, 0xc67178f2e372532bULL,
    0xca273eceea26619cULL, 0xd186b8c721c0c207ULL, 0xeada7dd6cde0eb1eULL, 0xf57d4f7fee6ed178ULL,
    0x06f067aa72176fbaULL, 0x0a637dc5a2c898a6ULL, 0x113f9804bef90daeULL, 0x1b710b35131c471bULL,
    0x28db77f523047d84ULL, 0x32caab7b40c72493ULL, 0x3c9ebe0a15c9bebcULL, 0x431d67c49c100d4cULL,
    0x4cc5d4becb3e42b6ULL, 0x597f299cfc657e2aULL, 0x5fcb6fab3ad6faecULL, 0x6c44198c4a475817ULL,
};

#define ROR64(x, n) (((x) >> (n)) | ((x) << (64 - (n))))

static void sha512_block(sha512_ctx *c, const uint8_t *p)
{
    uint64_t w[80], a, b, d, e, f, g, h, cc, t1, t2;
    int i;
    for (i = 0; i < 16; i++) {
        w[i] = 0;
        for (int j = 0; j < 8; j++) w[i] = (w[i] << 8) | p[8 * i + j];
    }
    for (i = 16; i < 80; i++) {
        uint64_t s0 = ROR64(w[i - 15], 1) ^ ROR64(w[i - 15], 8) ^ (w[i - 15] >> 7);
        uint64_t s1 = ROR64(w[i - 2], 19) ^ ROR64(w[i - 2], 61) ^ (w[i - 2] >> 6);
        w[i] = w[i - 16] + s0 + w[i - 7] + s1;
    }
    a = c->h[0]; b = c->h[1]; cc = c->h[2]; d = c->h[3]; e = c->h[4]; f = c->h[5]; g = c->h[6]; h = c->h[7];
    for (i = 0; i < 80; i++) {
        t1 = h + (ROR64(e, 14) ^ ROR64(e, 18) ^ ROR64(e, 41)) + ((e & f) ^ (~e & g)) + K512[i] + w[i];
        t2 = (ROR64(a, 28) ^ ROR64(a, 34) ^ ROR64(a, 39)) + ((a & b) ^ (a & cc) ^ (b & cc));
        h = g; g = f; f = e; e = d + t1; d = cc; cc = b; b = a; a = t1 + t2;
    }
    c->h[0] += a; c->h[1] += b; c->h[2] += cc; c->h[3] += d; c->h[4] += e; c->h[5] += f; c->h[6] += g; c->h[7] += h;
}

void sha512_init(sha512_ctx *c)
{
    static const uint64_t iv[8] = {
        0x6a09e667f3bcc908ULL, 0xbb67ae8584caa73bULL, 0x3c6ef372fe94f82bULL, 0xa54ff53a5f1d36f1ULL,
        0x510e527fade682d1ULL, 0x9b05688c2b3e6c1fULL, 0x1f83d9abfb41bd6bULL, 0x5be0cd19137e2179ULL,
    };
    memcpy(c->h, iv, sizeof iv);
    c->n = 0;
    c->total = 0;
}

void sha512_update(sha512_ctx *c, const void *data, size_t len)
{
    const uint8_t *p = data;
    c->total += len;
    while (len) {
        size_t k = 128 - c->n;
        if (k > len) k = len;
        memcpy(c->buf + c->n, p, k);
        c->n += k; p += k; len -= k;
        if (c->n == 128) { sha512_block(c, c->buf); c->n = 0; }
    }
}

void sha512_final(sha512_ctx *c, uint8_t out[64])
{
    uint64_t bits = c->total * 8;
    uint8_t pad = 0x80, z = 0, l[16];
    sha512_update(c, &pad, 1);
    while (c->n != 112) sha512_update(c, &z, 1);
    memset(l, 0, 8);
    for (int i = 0; i < 8; i++) l[8 + i] = (uint8_t)(bits >> (56 - 8 * i));
    sha512_update(c, l, 16);
    for (int i = 0; i < 8; i++)
        for (int j = 0; j < 8; j++) out[8 * i + j] = (uint8_t)(c->h[i] >> (56 - 8 * j));
}

void sha512(const void *p, size_t len, uint8_t out[64])
{
    sha512_ctx c;
    sha512_init(&c);
    sha512_update(&c, p, len);
    sha512_final(&c, out);
}

/* ---------------- AES-128 ---------------- */
static uint8_t sbox[256];
static int sbox_ready;

static uint8_t gmul(uint8_t a, uint8_t b)
{
    uint8_t r = 0;
    while (b) {
        if (b & 1) r ^= a;
        a = (uint8_t)((a << 1) ^ ((a & 0x80) ? 0x1b : 0));
        b >>= 1;
    }
    return r;
}

static void make_sbox(void)
{
    for (int x = 0; x < 256; x++) {
        uint8_t inv = 0;
        if (x)
            for (int y = 1; y < 256; y++)
                if (gmul((uint8_t)x, (uint8_t)y) == 1) { inv = (uint8_t)y; break; }
        uint8_t s = inv, r = inv;
        for (int i = 0; i < 4; i++) { r = (uint8_t)((r << 1) | (r >> 7)); s ^= r; }
        sbox[x] = s ^ 0x63;
    }
    sbox_ready = 1;
}

void aes128_init(aes128_ctx *c, const uint8_t key[16])
{
    uint8_t rcon = 1;
    if (!sbox_ready) make_sbox();
    memcpy(c->rk, key, 16);
    for (int i = 16; i < 176; i += 4) {
        uint8_t t[4];
        memcpy(t, c->rk + i - 4, 4);
        if (i % 16 == 0) {
            uint8_t u = t[0];
            t[0] = sbox[t[1]] ^ rcon; t[1] = sbox[t[2]]; t[2] = sbox[t[3]]; t[3] = sbox[u];
            rcon = gmul(rcon, 2);
        }
        for (int j = 0; j < 4; j++) c->rk[i + j] = c->rk[i - 16 + j] ^ t[j];
    }
}

void aes128_encrypt_block(const aes128_ctx *c, const uint8_t in[16], uint8_t out[16])
{
    uint8_t s[16], t[16];
    for (int i = 0; i < 16; i++) s[i] = in[i] ^ c->rk[i];
    for (int r = 1; r <= 10; r++) {
        for (int i = 0; i < 16; i++) t[i] = sbox[s[(i + 4 * (i % 4)) % 16]];   /* SubBytes + ShiftRows */
        if (r < 10)
            for (int col = 0; col < 4; col++) {                                 /* MixColumns */
                uint8_t *q = t + 4 * col, a0 = q[0], a1 = q[1], a2 = q[2], a3 = q[3];
                q[0] = gmul(a0, 2) ^ gmul(a1, 3) ^ a2 ^ a3;
                q[1] = a0 ^ gmul(a1, 2) ^ gmul(a2, 3) ^ a3;
                q[2] = a0 ^ a1 ^ gmul(a2, 2) ^ gmul(a3, 3);
                q[3] = gmul(a0, 3) ^ a1 ^ a2 ^ gmul(a3, 2);
            }
        for (int i = 0; i < 16; i++) s[i] = t[i] ^ c->rk[16 * r + i];
    }
    memcpy(out, s, 16);
}

void aes_ctr_init(aes_ctr_ctx *c, const uint8_t key[16], const uint8_t iv[16])
{
    aes128_init(&c->aes, key);
    memcpy(c->ctr, iv, 16);
    c->used = 16;
}

void aes_ctr_xor(aes_ctr_ctx *c, uint8_t *buf, size_t len)
{
    for (size_t i = 0; i < len; i++) {
        if (c->used == 16) {
            aes128_encrypt_block(&c->aes, c->ctr, c->ks);
            for (int k = 15; k >= 0 && ++c->ctr[k] == 0; k--) {}
            c->used = 0;
        }
        buf[i] ^= c->ks[c->used++];
    }
}

/* ---------------- self test (FIPS-197 C.1, FIPS 180-2 "abc", SP 800-38A F.5.1) ---------------- */
static int hexeq(const uint8_t *p, const char *hex, size_t n)
{
    for (size_t i = 0; i < n; i++) {
        unsigned v;
        char b[3] = { hex[2 * i], hex[2 * i + 1], 0 };
        v = 0;
        for (int k = 0; k < 2; k++) v = v * 16 + (unsigned)(b[k] <= '9' ? b[k] - '0' : (b[k] | 32) - 'a' + 10);
        if (p[i] != v) return 0;
    }
    return 1;
}

int apcrypto_selftest(void (*say)(const char *fmt, ...))
{
    int bad = 0;
    uint8_t out[64], key[16], pt[16];
    aes128_ctx a;
    for (int i = 0; i < 16; i++) { key[i] = (uint8_t)i; pt[i] = (uint8_t)(i * 0x11); }
    aes128_init(&a, key);
    aes128_encrypt_block(&a, pt, out);
    if (!hexeq(out, "69c4e0d86a7b0430d8cdb78070b4c55a", 16)) { say("selftest: AES-128 FIPS-197 C.1 FAILED"); bad++; }
    sha512("abc", 3, out);
    if (!hexeq(out, "ddaf35a193617abacc417349ae20413112e6fa4e89a97ea20a9eeee64b55d39a"
                    "2192992a274fc1a836ba3c23a3feebbd454d4423643ce80e2a9ac94fa54ca49f", 64)) { say("selftest: SHA-512 abc FAILED"); bad++; }
    {   /* SP 800-38A F.5.1 CTR-AES128, first two blocks, fed in odd-sized pieces */
        static const uint8_t k[16] = { 0x2b,0x7e,0x15,0x16,0x28,0xae,0xd2,0xa6,0xab,0xf7,0x15,0x88,0x09,0xcf,0x4f,0x3c };
        static const uint8_t iv[16] = { 0xf0,0xf1,0xf2,0xf3,0xf4,0xf5,0xf6,0xf7,0xf8,0xf9,0xfa,0xfb,0xfc,0xfd,0xfe,0xff };
        uint8_t b[32];
        aes_ctr_ctx c;
        const char *p1 = "6bc1bee22e409f96e93d7e117393172aae2d8a571e03ac9c9eb76fac45af8e51";
        for (int i = 0; i < 32; i++) { char h[3] = { p1[2 * i], p1[2 * i + 1], 0 }; unsigned v = 0;
            for (int j = 0; j < 2; j++) { v = v * 16 + (unsigned)(h[j] <= '9' ? h[j] - '0' : h[j] - 'a' + 10); }
            b[i] = (uint8_t)v; }
        aes_ctr_init(&c, k, iv);
        aes_ctr_xor(&c, b, 5); aes_ctr_xor(&c, b + 5, 20); aes_ctr_xor(&c, b + 25, 7);
        if (!hexeq(b, "874d6191b620e3261bef6864990db6ce9806f66b7970fdff8617187bb9fffdff", 32)) { say("selftest: AES-CTR SP800-38A FAILED"); bad++; }
    }
    say("selftest: %s", bad ? "FAILED" : "AES-128, AES-CTR (split calls), SHA-512 OK");
    return bad;
}
