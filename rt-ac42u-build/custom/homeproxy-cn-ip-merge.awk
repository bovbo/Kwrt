# HP_CN_IP_MERGE_V1
# Validate/canonicalise CIDRs and remove duplicates or prefixes covered by a
# broader prefix. BusyBox awk compatible; no 128-bit integer arithmetic needed.
#
# Usage:
#   awk -v family=4 -v mode=normalize -f homeproxy-cn-ip-merge.awk input.txt
#   sort -t'|' -k1,1n -k2,2 ...
#   awk -v family=4 -v mode=compact -f homeproxy-cn-ip-merge.awk sorted.txt
#
function trim(s) { sub(/^[ \t\r]+/, "", s); sub(/[ \t\r]+$/, "", s); return s }

function hexval(s,    i,c,n,v) {
  s=tolower(s); v=0;
  for (i=1; i<=length(s); i++) {
    c=substr(s,i,1); n=index("0123456789abcdef",c)-1;
    if (n<0) return -1;
    v=v*16+n;
  }
  return v;
}

function parse4(cidr,    n,a,p,i,o,mask,net,parts) {
  n=split(cidr,parts,"/");
  if (n!=2 || parts[1]=="" || parts[2]!~/^[0-9]+$/) return 0;
  p=parts[2]+0; if (p<0 || p>32) return 0;
  n=split(parts[1],a,"."); if (n!=4) return 0;
  net=0;
  for (i=1;i<=4;i++) {
    if (a[i]!~/^[0-9]+$/ || length(a[i])>3 || a[i]+0>255 || (length(a[i])>1 && substr(a[i],1,1)=="0")) return 0;
    net=net*256+(a[i]+0);
  }
  mask=2^(32-p); net=int(net/mask)*mask;
  o=int(net/16777216); net-=o*16777216; parts[1]=o;
  o=int(net/65536); net-=o*65536; parts[2]=o;
  o=int(net/256); net-=o*256; parts[3]=o; parts[4]=net;
  canon=parts[1] "." parts[2] "." parts[3] "." parts[4] "/" p;
  prefix=p; net4=0; for(i=1;i<=4;i++) net4=net4*256+parts[i];
  sortkey=sprintf("%010.0f", net4);
  return 1;
}

function split_groups(s, arr,    n,i) {
  if (s=="") return 0;
  n=split(s,arr,":");
  for (i=1;i<=n;i++) if (arr[i]=="") return -1;
  return n;
}

function parse6(cidr,    parts,n,p,s,pos,left,right,ln,rn,la,ra,i,j,v,full,rem,step,key) {
  n=split(cidr,parts,"/");
  if (n!=2 || parts[1]=="" || parts[2]!~/^[0-9]+$/) return 0;
  p=parts[2]+0; if (p<0 || p>128) return 0;
  s=tolower(parts[1]);
  if (s !~ /^[0-9a-f:]+$/ || index(s,":::")>0) return 0;
  if (substr(s,1,1)==":" && substr(s,1,2)!="::") return 0;
  if (substr(s,length(s),1)==":" && substr(s,length(s)-1,2)!="::") return 0;
  pos=index(s,"::");
  for (i=1;i<=8;i++) g6[i]=0;
  if (pos>0) {
    if (index(substr(s,pos+2),"::")>0) return 0;
    left=substr(s,1,pos-1); right=substr(s,pos+2);
    ln=split_groups(left,la); rn=split_groups(right,ra);
    if (ln<0 || rn<0 || ln+rn>=8) return 0;
    j=1;
    for (i=1;i<=ln;i++) { v=hexval(la[i]); if(v<0||length(la[i])>4)return 0; g6[j++]=v; }
    j=9-rn;
    for (i=1;i<=rn;i++) { v=hexval(ra[i]); if(v<0||length(ra[i])>4)return 0; g6[j++]=v; }
  } else {
    ln=split_groups(s,la); if (ln!=8) return 0;
    for (i=1;i<=8;i++) { v=hexval(la[i]); if(v<0||length(la[i])>4)return 0; g6[i]=v; }
  }
  full=int(p/16); rem=p%16;
  for (i=1;i<=8;i++) {
    if (i<=full) continue;
    if (i==full+1 && rem>0) { step=2^(16-rem); g6[i]=int(g6[i]/step)*step; }
    else g6[i]=0;
  }
  canon=""; key="";
  for (i=1;i<=8;i++) { if(i>1){canon=canon ":";key=key ":";} canon=canon sprintf("%x",g6[i]); key=key sprintf("%04x",g6[i]); }
  canon=canon "/" p;
  prefix=p; sortkey=key; net6=key;
  return 1;
}

function compact4(net,p,    q,step,parent,k) {
  for(q=0;q<=p;q++) {
    step=2^(32-q); parent=int(net/step)*step;
    k=q SUBSEP sprintf("%.0f",parent);
    if(k in seen) return 1;
  }
  k=p SUBSEP sprintf("%.0f",net); seen[k]=1;
  return 0;
}

function compact6(cidr,p,    a,i,q,full,rem,step,val,k,key) {
  split(cidr,a,"/"); split(a[1],a,":");
  for(i=1;i<=8;i++) g6[i]=hexval(a[i]);
  for(q=0;q<=p;q++) {
    full=int(q/16); rem=q%16; key="";
    for(i=1;i<=8;i++) {
      val=g6[i];
      if(i<=full) { }
      else if(i==full+1 && rem>0) { step=2^(16-rem); val=int(val/step)*step; }
      else val=0;
      if(i>1) key=key ":";
      key=key sprintf("%04x",val);
    }
    k=q SUBSEP key; if(k in seen) return 1;
  }
  k=p SUBSEP net6; seen[k]=1;
  return 0;
}

BEGIN { bad=0; count=0; }
{
  line=trim($0);
  if(line=="" || line ~ /^#/) next;
  if(mode=="normalize") {
    if(family==4) ok=parse4(line); else ok=parse6(line);
    if(!ok) {
      bad++;
      printf("invalid IPv%d CIDR at line %d: %s\n",family,NR,line) > "/dev/stderr";
      next;
    }
    printf("%d|%s|%s\n",prefix,sortkey,canon);
    count++;
  }
  else if(mode=="compact") {
    n=split(line,a,"|");
    if(n!=3 || a[1]!~/^[0-9]+$/) { bad++; next; }
    p=a[1]+0; cidr=a[3];
    if(family==4) {
      net=a[2]+0;
      if(compact4(net,p)) next;
    }
    else {
      net6=a[2];
      if(compact6(cidr,p)) next;
    }
    print cidr; count++;
  }
  else bad++;
}
END {
  if(bad>0) exit 1;
  if(mode=="normalize" && count==0) exit 1;
}
