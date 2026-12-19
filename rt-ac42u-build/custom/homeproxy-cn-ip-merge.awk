# HP_CN_IP_MERGE_V2 HP_CN_IP_MERGE_V3 HP_CN_IP_MANUAL_V3
# Validate/canonicalise CIDRs and remove duplicates or prefixes covered by a
# broader prefix. BusyBox awk compatible; no 128-bit integer arithmetic needed.
#
# Usage:
#   awk -v family=4 -v mode=normalize -f homeproxy-cn-ip-merge.awk input.txt
#   LC_ALL=C sort normalized.txt > sorted.txt     (plain whole-line sort)
#   awk -v family=4 -v mode=compact -f homeproxy-cn-ip-merge.awk sorted.txt
#
# V3: normalize emits "sortkey|ppp|cidr" (fixed-width start key, 3-digit
# prefix) so a PLAIN whole-line sort gives start asc, broader prefix first.
# The router's BusyBox sort is built without FEATURE_SORT_BIG and silently
# ignores -t/-k; the V2 "-t'|' -k2,2 -k1,1n" order therefore came out wrong
# there and the single-pass compactor dropped almost every CIDR. compact now
# also verifies the order and fails closed instead of losing entries.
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
  p=parts[2]+0; if (p<1 || p>32) return 0;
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
  p=parts[2]+0; if (p<1 || p>128) return 0;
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

# HP_CN_IP_MERGE_V2: single-pass containment. Input must be sorted by
# sortkey asc, then prefix asc (broader first at the same start). A canonical
# CIDR is covered iff its end <= running max end of kept prefixes: any
# covering prefix starts at or before it, and partial overlap cannot occur
# between canonical CIDRs. O(n) instead of O(n*prefix) parent lookups.
function endkey6(key,p,    a,i,full,rem,g,out) {
  split(key,a,":"); full=int(p/16); rem=p%16; out="";
  for(i=1;i<=8;i++) {
    g=hexval(a[i]);
    if(i<=full) { }
    else if(i==full+1 && rem>0) g=g+(2^(16-rem)-1);
    else g=65535;
    if(i>1) out=out ":";
    out=out sprintf("%04x",g);
  }
  return out;
}

BEGIN { bad=0; count=0; maxend=-1; maxend6=""; seenrow=0; prevsk=""; prevp=-1; }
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
    printf("%s|%03d|%s\n",sortkey,prefix,canon);
    count++;
  }
  else if(mode=="compact") {
    n=split(line,a,"|");
    if(n!=3 || a[2]!~/^[0-9][0-9][0-9]$/) { bad++; next; }
    p=a[2]+0; cidr=a[3]; sk=a[1] "";
    # fail closed on unsorted input (plain-sort contract broken)
    if(count>0 || seenrow) {
      if(sk < prevsk || (sk == prevsk && p < prevp)) {
        printf("unsorted compact input at line %d: %s\n",NR,line) > "/dev/stderr";
        bad++; exit 1;
      }
    }
    seenrow=1; prevsk=sk; prevp=p;
    if(family==4) {
      net=a[1]+0; end=net+(2^(32-p))-1;
      if(count>0 && end<=maxend) next;
      if(end>maxend) maxend=end;
    }
    else {
      ek=endkey6(a[1],p);
      if(count>0 && (ek "")<=(maxend6 "")) next;
      if((ek "")>(maxend6 "")) maxend6=ek;
    }
    print cidr; count++;
  }
  else bad++;
}
END {
  if(bad>0) exit 1;
  if(mode=="normalize" && count==0) exit 1;
}
