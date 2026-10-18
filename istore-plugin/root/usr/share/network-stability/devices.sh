#!/bin/sh
# Passive discovery only: leases + IPv4/IPv6 neighbours on LAN bridges.
ns_device_rows() {
    local path name expiry mac ip hostname client
    for path in /sys/class/net/*/bridge; do
        [ -d "$path" ] || continue
        name=${path%/bridge}; name=${name##*/}
        printf 'bridge\t%s\n' "$name"
    done
    for path in /sys/class/net/*/address; do
        [ -r "$path" ] || continue
        printf 'own\t%s\n' "$(cat "$path")"
    done
    if [ -r "${NS_LEASE_FILE:-/tmp/dhcp.leases}" ]; then
        while read -r expiry mac ip hostname client; do
            printf 'lease\t%s\t%s\t%s\t%s\n' "$mac" "$ip" "$hostname" "$expiry"
        done < "${NS_LEASE_FILE:-/tmp/dhcp.leases}"
    fi
    { ip -4 neigh show nud all 2>/dev/null; ip -6 neigh show nud all 2>/dev/null; } | awk '
        { dev=""; mac=""; state="";
          for (i=2;i<=NF;i++) {
              if ($i=="dev") dev=$(i+1);
              if ($i=="lladdr") mac=$(i+1);
              if ($i ~ /^(REACHABLE|STALE|DELAY|PROBE|PERMANENT|NOARP|FAILED|INCOMPLETE)$/) state=$i;
          }
          if (mac!="") printf "neigh\t%s\t%s\t%s\t%s\n",mac,$1,dev,state;
        }'
}
ns_device_inventory() {
    ns_device_rows | awk -F '\t' -v now="$(date +%s)" '
        function validmac(v, a,n,i) {
            n=split(v,a,":"); if(n!=6 || v=="00:00:00:00:00:00") return 0;
            for(i=1;i<=6;i++) if(a[i] !~ /^[0-9a-f][0-9a-f]$/) return 0;
            return substr(a[1],2,1) ~ /^[02468ace]$/;
        }
        function ipv4(v, a,n,i) {
            n=split(v,a,"."); if(n!=4) return 0;
            for(i=1;i<=4;i++) if(a[i] !~ /^[0-9]+$/ || a[i]>255 || (length(a[i])>1 && substr(a[i],1,1)=="0")) return 0;
            return a[1]>0 && a[1]<224 && a[1]!=127;
        }
        function address(m,v) {
            if (!seen[m SUBSEP v] && counts[m]<8) {
                seen[m SUBSEP v]=1; counts[m]++; addresses[m]=addresses[m] (addresses[m]!="" ? " " : "") v;
            }
            if (primary[m]=="" || (index(primary[m],":") && ipv4(v))) primary[m]=v;
        }
        $1=="bridge" { bridges[$2]=1; next; }
        $1=="own" { own[tolower($2)]=1; next; }
        {
            m=tolower($2); if(!validmac(m) || own[m]) next;
            if($1=="lease") {
                if(!ipv4($3) || $5 !~ /^[0-9]+$/ || ($5!=0 && $5<now)) next;
                if(!devices[m] && total>=256) next;
                if(!devices[m]) { devices[m]=1; total++; }
                names[m]=$4; leased[m]=1; address(m,$3);
            } else if($1=="neigh") {
                if(!bridges[$4] || $5=="FAILED" || $5=="INCOMPLETE") next;
                if(!ipv4($3) && !($3 ~ /^[0-9a-fA-F:]+$/ && index($3,":"))) next;
                if(!devices[m] && total>=256) next;
                if(!devices[m]) { devices[m]=1; total++; }
                address(m,$3);
                if(interfaces[m]=="" || $5=="REACHABLE") interfaces[m]=$4;
                if($5=="REACHABLE") reachable[m]=1;
            }
        }
        END {
            for(m in devices) printf "%s\t%s\t%s\t%s\t%s\t%s\n",m,primary[m],
                (names[m]!="" ? names[m] : "*"),(interfaces[m]!="" ? interfaces[m] : "-"),
                (reachable[m] ? "reachable" : (leased[m] ? "lease" : "discovered")),addresses[m];
        }' | sort
}
