#include <stdio.h>
#include <stdlib.h>
#include <libproc.h>
extern pid_t responsibility_get_pid_responsible_for_pid(pid_t);
int main(int c,char**v){for(int i=1;i<c;i++){pid_t p=atoi(v[i]),r=responsibility_get_pid_responsible_for_pid(p);char a[4096]="?",b[4096]="?";proc_pidpath(p,a,4096);proc_pidpath(r,b,4096);printf("%d %s\n   responsible: %d %s\n",p,a,r,b);}}
