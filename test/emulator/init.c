/* freestanding init for the radio's 3.0 kernel: load modules, report, power off */
static long sc(long n,long a,long b,long c,long d,long e,long f){register long r7 __asm__("r7")=n,r0 __asm__("r0")=a,r1 __asm__("r1")=b,r2 __asm__("r2")=c,r3 __asm__("r3")=d,r4 __asm__("r4")=e,r5 __asm__("r5")=f;
 __asm__ volatile("svc 0":"+r"(r0):"r"(r7),"r"(r1),"r"(r2),"r"(r3),"r"(r4),"r"(r5):"memory");return r0;}
#define S3(n,a,b,c) sc(n,(long)(a),(long)(b),(long)(c),0,0,0)
static void out(const char*s){long n=0;while(s[n])n++;S3(4,1,s,n);}
static void num(long v){char b[16];int i=15;int neg=v<0;unsigned long u=neg?-v:v;b[i]=0;do{unsigned q=0,x=u;while(x>=10000){x-=10000;q+=1000;}while(x>=10){x-=10;q++;}b[--i]='0'+x;u=q;}while(u);if(neg)b[--i]='-';out(b+i);}
static char buf[8<<20], lg[1<<17];
static void cat(const char*p){long fd=S3(5,p,0,0),n;out("--- ");out(p);out("\n");if(fd<0)return;while((n=S3(3,fd,buf,4096))>0)S3(4,1,buf,n);S3(6,fd,0,0);}
static const char*mods[]={"arc4","hmac","sha256_generic","ccm","cfg80211","bluetooth","rfcomm","btusb","8821cu",0};
void _start(void){
 sc(21,(long)"proc",(long)"/proc",(long)"proc",0,0,0); sc(21,(long)"sysfs",(long)"/sys",(long)"sysfs",0,0,0);
 cat("/proc/version");
 for(int i=0;mods[i];i++){char p[64]="/m/";int k=3,j=0;while(mods[i][j])p[k++]=mods[i][j++];p[k++]='.';p[k++]='k';p[k++]='o';p[k]=0;
  long fd=S3(5,p,0,0),len=0,n;while(fd>=0&&(n=S3(3,fd,buf+len,sizeof buf-len))>0)len+=n;S3(6,fd,0,0);
  long r=S3(128,buf,len,"");out("LOAD ");out(mods[i]);out(r?" FAIL ":" ok ");if(r)num(r);out("\n");}
 long hs=S3(281,31,3,1);out("bluetooth HCI socket: ");num(hs);out("\n");
 long rs=S3(281,31,1,3);out("rfcomm socket: ");num(rs);out("\n");
 cat("/proc/modules"); cat("/proc/crypto_none");
 long n=S3(103,3,lg,sizeof lg-1);out("--- dmesg\n");if(n>0)S3(4,1,lg,n);
 out("DONE\n"); sc(88,0xfee1dead,672274793,0x4321fedc,0,0,0); for(;;);
}
void*memset(void*d,int c,unsigned n){volatile unsigned char*p=d;while(n--)*p++=c;return d;}
