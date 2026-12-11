/* Test-only TDLib ABI double; never built or loaded by production code. */
#include <stdio.h>
#include <string.h>
#include <time.h>
#include <pthread.h>
#include <stdatomic.h>
static char queue[512][1024];
static char result[1024];
static unsigned head, tail;
static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t ready = PTHREAD_COND_INITIALIZER;
static _Atomic unsigned long receive_calls;
unsigned long td_fixture_receive_calls(void) { return atomic_load(&receive_calls); }
int td_create_client_id(void) {
    pthread_mutex_lock(&lock);
    head=tail=0;
    atomic_store(&receive_calls,0);
    pthread_mutex_unlock(&lock);
    return 1;
}
const char *td_execute(const char *request) { (void)request; return "{\"@type\":\"ok\"}"; }
static void send_locked(int id,const char *request) {
    (void)id;
    if(strstr(request,"neverReply")) return;
    if(strstr(request,"invalidJson")) {
        snprintf(queue[tail++%512],1024,"not-json");
        return;
    }
    if(strstr(request,"\"close\"")) {
        snprintf(queue[tail++%512],1024,"{\"@client_id\":1,\"@type\":\"updateAuthorizationState\",\"authorization_state\":{\"@type\":\"authorizationStateClosed\"}}");
        return;
    }
    const char *extra=strstr(request,"\"@extra\":\"");
    if(!extra) return;
    extra+=10;
    char correlation[64]={0};
    size_t length=strcspn(extra,"\"");
    if(length>=sizeof(correlation)) return;
    memcpy(correlation,extra,length);
    if(strstr(request,"rateLimited"))
        snprintf(queue[tail++%512],1024,"{\"@client_id\":1,\"@type\":\"error\",\"@extra\":\"%s\",\"code\":429,\"message\":\"Too Many Requests: retry after 23\"}",correlation);
    else if(strstr(request,"getOption"))
        snprintf(queue[tail++%512],1024,"{\"@client_id\":1,\"@type\":\"optionValueString\",\"@extra\":\"%s\",\"value\":\"1.8.69\"}",correlation);
    else
        snprintf(queue[tail++%512],1024,"{\"@client_id\":1,\"@type\":\"ok\",\"@extra\":\"%s\"}",correlation);
}
void td_send(int id,const char *request) {
    pthread_mutex_lock(&lock);
    send_locked(id, request);
    pthread_cond_signal(&ready);
    pthread_mutex_unlock(&lock);
}
const char *td_receive(double timeout) {
    atomic_fetch_add(&receive_calls,1);
    struct timespec deadline;
    clock_gettime(CLOCK_REALTIME,&deadline);
    long nanos=(long)(timeout*1000000000);
    deadline.tv_sec+=nanos/1000000000;
    deadline.tv_nsec+=nanos%1000000000;
    if(deadline.tv_nsec>=1000000000) { deadline.tv_sec++; deadline.tv_nsec-=1000000000; }
    pthread_mutex_lock(&lock);
    while(head==tail) {
        if(pthread_cond_timedwait(&ready,&lock,&deadline)) break;
    }
    const char *value=0;
    if(head!=tail) { strcpy(result,queue[head++%512]); value=result; }
    pthread_mutex_unlock(&lock);
    return value;
}
