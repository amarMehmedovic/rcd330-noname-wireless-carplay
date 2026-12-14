/* EMULATOR ONLY. The emulator's software GL stand-in (dmaniaa's gl_fb_shim) lacks a few functions that the radio's
 * real GLES library has and that the Phones add-on (wcpui/) uses to read state before changing it and to put it
 * back. Loaded before everything else (ld.so.preload) by hmi-screen/apply.sh wcpui.
 *  - colour mask: the stand-in always writes all four channels; reported and accepted as such.
 *  - vertex attribute queries: answered from a record kept here of what was set (the calls are passed on). */
#define _GNU_SOURCE
#include <dlfcn.h>
#include <stdint.h>

void glGetBooleanv(unsigned name, unsigned char *out) { (void)name; out[0] = out[1] = out[2] = out[3] = 1; }
void glColorMask(unsigned char r, unsigned char g, unsigned char b, unsigned char a) { (void)r; (void)g; (void)b; (void)a; }

static struct { int en, size, type, norm, stride, buf; const void *ptr; } va[16];
static int array_buf;
#define NEXT(type, name) static __typeof__(type) real; if (!real) real = (__typeof__(type))dlsym(RTLD_NEXT, name)

void glBindBuffer(unsigned target, unsigned buf)
{
    NEXT(void (*)(unsigned, unsigned), "glBindBuffer");
    if (target == 0x8892) array_buf = (int)buf;
    if (real) real(target, buf);
}
void glEnableVertexAttribArray(unsigned i)
{
    NEXT(void (*)(unsigned), "glEnableVertexAttribArray");
    if (i < 16) va[i].en = 1;
    if (real) real(i);
}
void glDisableVertexAttribArray(unsigned i)
{
    NEXT(void (*)(unsigned), "glDisableVertexAttribArray");
    if (i < 16) va[i].en = 0;
    if (real) real(i);
}
void glVertexAttribPointer(unsigned i, int size, unsigned type, unsigned char norm, int stride, const void *ptr)
{
    NEXT(void (*)(unsigned, int, unsigned, unsigned char, int, const void *), "glVertexAttribPointer");
    if (i < 16) { va[i].size = size; va[i].type = (int)type; va[i].norm = norm; va[i].stride = stride; va[i].ptr = ptr; va[i].buf = array_buf; }
    if (real) real(i, size, type, norm, stride, ptr);
}
void glGetVertexAttribiv(unsigned i, unsigned name, int *out)
{
    if (i >= 16) return;
    *out = name == 0x8622 ? va[i].en : name == 0x8623 ? va[i].size : name == 0x8624 ? va[i].stride :
           name == 0x8625 ? va[i].type : name == 0x886A ? va[i].norm : name == 0x889F ? va[i].buf : 0;
}
void glGetVertexAttribPointerv(unsigned i, unsigned name, void **out) { (void)name; if (i < 16) *out = (void *)(uintptr_t)va[i].ptr; }

/* blend function and active texture unit: the stand-in keeps them but does not report them */
static int blend[4] = { 0x0302, 0x0303, 1, 0x0303 }, unit = 0x84C0;     /* the stand-in's starting values */
void glBlendFunc(unsigned s, unsigned d)
{
    NEXT(void (*)(unsigned, unsigned), "glBlendFunc");
    blend[0] = blend[2] = (int)s; blend[1] = blend[3] = (int)d;
    if (real) real(s, d);
}
void glBlendFuncSeparate(unsigned s, unsigned d, unsigned sa, unsigned da)
{
    NEXT(void (*)(unsigned, unsigned, unsigned, unsigned), "glBlendFuncSeparate");
    blend[0] = (int)s; blend[1] = (int)d; blend[2] = (int)sa; blend[3] = (int)da;
    if (real) real(s, d, sa, da);
}
void glActiveTexture(unsigned t)
{
    NEXT(void (*)(unsigned), "glActiveTexture");
    unit = (int)t;
    if (real) real(t);
}
void glGetIntegerv(unsigned name, int *out)
{
    NEXT(void (*)(unsigned, int *), "glGetIntegerv");
    if (name == 0x80C9) *out = blend[0];
    else if (name == 0x80C8) *out = blend[1];
    else if (name == 0x80CB) *out = blend[2];
    else if (name == 0x80CA) *out = blend[3];
    else if (name == 0x84E0) *out = unit;
    else if (name == 0x8869) *out = 16;
    else if (real) real(name, out);
}
