/* Test-only upstream ABI: no desktop/system calls. */
#include "cua_driver_abi.h"
#include <pthread.h>
#include <stdatomic.h>
#include <string.h>
#include <unistd.h>
struct CuaDriverHandle { int fixture; };
struct CuaDriverSessionHandle { int fixture; };
struct CuaDriverOperation { atomic_int cancelled; CuaDriverCompletionV1 cb; void *ctx; };
static atomic_int calls = 0, releases = 0, sessions = 0, runtimes = 0;
int fixture_count(int kind) { return kind == 0 ? atomic_load(&calls) : kind == 1 ? atomic_load(&releases) : kind == 2 ? atomic_load(&sessions) : atomic_load(&runtimes); }
bool cua_driver_abi_is_compatible_v1(uint16_t major, uint16_t minor) { return major == 1 && minor == 1; }
void cua_driver_buffer_free_v1(CuaDriverBuffer *b) { if(b) {free(b->data); memset(b,0,sizeof(*b));} }
CuaDriverStatus cua_driver_create_v1(const uint8_t *p,size_t n,CuaDriverHandle **out,CuaDriverBuffer *err) {
 (void)err; char *s=strndup((const char*)p,n);
 if(!strstr(s,"standard")){free(s);return 1;}free(s);
 *out=calloc(1,sizeof(**out)); atomic_fetch_add(&runtimes,1); return 0;
}
void cua_driver_destroy_v1(CuaDriverHandle **p) {if(p&&*p){free(*p);*p=NULL;atomic_fetch_sub(&runtimes,1);}}
CuaDriverStatus cua_driver_session_create_v1(CuaDriverHandle *h,const uint8_t *p,size_t n,CuaDriverSessionHandle **out,CuaDriverBuffer *err) {
 (void)p;(void)n;(void)err;if(!h)return 1;*out=calloc(1,sizeof(**out));atomic_fetch_add(&sessions,1);return 0;
}
void cua_driver_session_destroy_v1(CuaDriverSessionHandle **p){if(p&&*p){free(*p);*p=NULL;atomic_fetch_sub(&sessions,1);}}
static CuaDriverBuffer buffer(const char *s){CuaDriverBuffer b={0}; b.len=strlen(s);b.capacity=b.len;b.data=(uint8_t*)strdup(s);return b;}
static void *finish(void *p){CuaDriverOperation *op=p;usleep(25000);CuaDriverBuffer empty={0};
 if(atomic_load(&op->cancelled))op->cb(op->ctx,5,empty,buffer("cancelled"));
 else op->cb(op->ctx,0,buffer("{\"isError\":false,\"structuredContent\":{\"pid\":123,\"snapshot_id\":\"fixture\"}}"),empty);
 return NULL;
}
CuaDriverStatus cua_driver_session_invoke_v1(CuaDriverSessionHandle *s,const uint8_t *name,size_t nn,const uint8_t *args,size_t an,CuaDriverCompletionV1 cb,void *ctx,CuaDriverOperation **out,CuaDriverBuffer *err){
 (void)args;(void)an;(void)err; if(!s||nn!=16||memcmp(name,"get_window_state",16))return 1;
 atomic_fetch_add(&calls,1);CuaDriverOperation *op=calloc(1,sizeof(*op));op->cb=cb;op->ctx=ctx;*out=op;
 pthread_t t;if(pthread_create(&t,NULL,finish,op))return 6;pthread_detach(t);return 0;
}
void cua_driver_operation_cancel_v1(CuaDriverOperation *p){if(p)atomic_store(&p->cancelled,1);}
void cua_driver_operation_release_v1(CuaDriverOperation **p){if(p&&*p){free(*p);*p=NULL;atomic_fetch_add(&releases,1);}}
