# Read only the saved Docker selector before contacting any engine. The full
# private manifest is decoded and validated in the selected release image.
# LC_ALL=C makes UTF-8 escapes from older pretty-printed JSON byte-exact.
function fail() { exit 1 }
function hex4(    k,n,h) {
  if (pos+3>length(doc)) fail()
  n=0
  for (k=0;k<4;k++) {
    h=index("0123456789abcdef",tolower(substr(doc,pos++,1)))-1
    if (h<0) fail()
    n=n*16+h
  }
  return n
}
function utf8(n) {
  if (n==0 || (n>=55296 && n<=57343)) fail()
  if (n<128) return sprintf("%c",n)
  if (n<2048) return sprintf("%c%c",192+int(n/64),128+n%64)
  if (n<65536) return sprintf("%c%c%c",224+int(n/4096),128+int(n/64)%64,128+n%64)
  return sprintf("%c%c%c%c",240+int(n/262144),128+int(n/4096)%64,128+int(n/64)%64,128+n%64)
}
function string(decode,    c,v,n,lo) {
  v=""
  while (pos<=length(doc)) {
    c=substr(doc,pos++,1)
    if (c=="\"") return v
    if (c!="\\") { if (decode) v=v c; continue }
    c=substr(doc,pos++,1)
    if (!decode) continue
    if (c=="u") {
      n=hex4()
      if (n>=55296 && n<=56319) {
        if (substr(doc,pos,2)!="\\u") fail()
        pos+=2; lo=hex4()
        if (lo<56320 || lo>57343) fail()
        n=65536+1024*(n-55296)+lo-56320
      }
      v=v utf8(n)
    } else if (c=="\\" || c=="/" || c=="\"") v=v c
    else if (c=="b") v=v "\b"
    else if (c=="f") v=v "\f"
    else if (c=="n") v=v "\n"
    else if (c=="r") v=v "\r"
    else if (c=="t") v=v "\t"
    else fail()
  }
  fail()
}
function space() { while (substr(doc,pos,1) ~ /[[:space:]]/) pos++ }
{ doc=doc $0 "\n" }
END {
  pos=1; space()
  if (substr(doc,pos++,1)!="{") fail()
  depth=1; expect_key=1
  while (depth && pos<=length(doc)) {
    c=substr(doc,pos++,1)
    if (c=="{" || c=="[") { depth++; continue }
    if (c=="}" || c=="]") { depth--; continue }
    if (depth==1 && c==",") { expect_key=1; continue }
    if (c!="\"") continue
    if (depth!=1 || !expect_key) { string(0); continue }
    expect_key=0
    key=string(1)
    space()
    if (substr(doc,pos++,1)!=":") fail()
    if (key !~ /^(version|context|controller_context|controller_endpoint|daemon|repository|worker|workspace)$/) continue
    if (key in fields) fail()
    space()
    if (key=="version" && substr(doc,pos,1)=="3") { pos++; fields[key]="3" }
    else if (key!="version" && substr(doc,pos,1)=="\"") { pos++; fields[key]=string(1) }
    else if ((key=="context" || key=="controller_context") && substr(doc,pos,4)=="null") { pos+=4; fields[key]="" }
    else fail()
    space()
    if (substr(doc,pos,1) !~ /^[,}]$/) fail()
  }
  space()
  if (pos<=length(doc) || fields["context"] ~ /[[:cntrl:]]/ ||
      fields["controller_endpoint"] ~ /[[:cntrl:]]/ || fields["daemon"] ~ /[[:cntrl:]]/) fail()
  if (fields["version"]!="3" || fields["worker"]!="ryker-pool" || fields["workspace"]!="ryker-compose" ||
      fields["repository"]!=ENVIRON["RYKER_POOL_REPOSITORY"] || !("controller_context" in fields) ||
      fields["context"]!=fields["controller_context"]) fail()
  if (depth!=0 || !("context" in fields) || !length(fields["controller_endpoint"]) || !length(fields["daemon"])) fail()
  print fields["context"]; print fields["controller_endpoint"]; print fields["daemon"]
}
