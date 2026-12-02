#ifndef AM_LITERAL_CIPHER_H
#define AM_LITERAL_CIPHER_H
#include <stdint.h>
#include <stddef.h>

static uint32_t am_lit_word(const uint8_t *p) {
    return (uint32_t)p[0] | ((uint32_t)p[1]<<8) | ((uint32_t)p[2]<<16) | ((uint32_t)p[3]<<24);
}
static uint32_t am_lit_rotate(uint32_t x,unsigned bits) { return (x<<bits)|(x>>(32-bits)); }
#define AM_LIT_Q(a,b,c,d) do { \
    a+=b;d=am_lit_rotate(d^a,16);c+=d;b=am_lit_rotate(b^c,12); \
    a+=b;d=am_lit_rotate(d^a,8);c+=d;b=am_lit_rotate(b^c,7); \
} while (0)

// RFC 8439 section 2.3: no allocation, executable-memory changes, or I/O.
static void am_lit_block(uint8_t out[64],const uint8_t key[32],uint32_t counter,const uint8_t nonce[12]) {
    uint32_t initial[16],x[16];
    initial[0]=0x61707865;initial[1]=0x3320646e;initial[2]=0x79622d32;initial[3]=0x6b206574;
    for (unsigned i=0;i<8;i++) initial[i+4]=am_lit_word(key+i*4);
    initial[12]=counter;
    for (unsigned i=0;i<3;i++) initial[i+13]=am_lit_word(nonce+i*4);
    for (unsigned i=0;i<16;i++) x[i]=initial[i];
    for (unsigned i=0;i<10;i++) {
        AM_LIT_Q(x[0],x[4],x[8],x[12]);AM_LIT_Q(x[1],x[5],x[9],x[13]);
        AM_LIT_Q(x[2],x[6],x[10],x[14]);AM_LIT_Q(x[3],x[7],x[11],x[15]);
        AM_LIT_Q(x[0],x[5],x[10],x[15]);AM_LIT_Q(x[1],x[6],x[11],x[12]);
        AM_LIT_Q(x[2],x[7],x[8],x[13]);AM_LIT_Q(x[3],x[4],x[9],x[14]);
    }
    for (unsigned i=0;i<16;i++) {
        uint32_t word=x[i]+initial[i];
        for (unsigned j=0;j<4;j++) out[i*4+j]=(uint8_t)(word>>(j*8));
    }
}
#undef AM_LIT_Q
#endif
