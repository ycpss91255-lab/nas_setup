IP=10.0.2.15
SOCK=/run/user/1000005/docker.sock
login() {
    sshpass -p "$2" ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -o PubkeyAuthentication=no \
        -o NumberOfPasswordPrompts=1 -o ConnectTimeout=30 "$1@$IP" "${3:-id -un}" </dev/null 2>&1 | tail -n 1
}
ldap_server() {
    debconf-set-selections <<'L'
slapd slapd/password1 password adminpw
slapd slapd/password2 password adminpw
slapd slapd/domain string example.com
slapd shared/organization string example
L
    apt-get update -q >/dev/null
    apt-get install -y -q slapd ldap-utils expect sshpass >/dev/null 2>&1
    openssl req -x509 -newkey rsa:2048 -nodes -days 30 -subj /CN=localhost -addext "subjectAltName=DNS:localhost,IP:$IP" \
        -keyout /etc/ldap/key.pem -out /etc/ldap/cert.pem 2>/dev/null
    chown openldap /etc/ldap/key.pem /etc/ldap/cert.pem
    ldapmodify -Q -Y EXTERNAL -H ldapi:/// >/dev/null <<'L'
dn: cn=config
changetype: modify
add: olcTLSCertificateFile
olcTLSCertificateFile: /etc/ldap/cert.pem
-
add: olcTLSCertificateKeyFile
olcTLSCertificateKeyFile: /etc/ldap/key.pem
L
    sed -i 's#^SLAPD_SERVICES=.*#SLAPD_SERVICES="ldaps:/// ldapi:///"#' /etc/default/slapd
    systemctl restart slapd
    ldapadd -x -D cn=admin,dc=example,dc=com -w adminpw -H ldapi:/// >/dev/null <<'L'
dn: ou=people,dc=example,dc=com
objectClass: organizationalUnit
ou: people

dn: ou=group,dc=example,dc=com
objectClass: organizationalUnit
ou: group

dn: cn=Domain Users,ou=group,dc=example,dc=com
objectClass: posixGroup
cn: Domain Users
gidNumber: 1000001

dn: cn=lab,ou=group,dc=example,dc=com
objectClass: posixGroup
cn: lab
gidNumber: 1000010
memberUid: alice
L
    local n=1000005 u
    for u in alice bob reader; do
        printf 'dn: uid=%s,ou=people,dc=example,dc=com\nobjectClass: inetOrgPerson\nobjectClass: posixAccount\nuid: %s\ncn: %s\nsn: %s\nuidNumber: %s\ngidNumber: 1000001\nhomeDirectory: /home/%s\nuserPassword: %spw\n\n' \
            "$u" "$u" "$u" "$u" "$n" "$u" "$u"
        n=$((n + 1))
    done | ldapadd -x -D cn=admin,dc=example,dc=com -w adminpw -H ldapi:/// >/dev/null
}
install_sssd() {
    cat > "$STATE/install.exp" <<X
set timeout 400
spawn bash $REPO/ldap/install-sssd-ldap.sh install --nas reader@$IP --domain example.com --allow-groups lab --sudo-groups lab --yes
expect {
  -re "reader 的密碼:" { sleep 1; send "readerpw\r"; exp_continue }
  eof {}
  timeout { exit 99 }
}
catch wait r
exit [lindex \$r 3]
X
    expect "$STATE/install.exp" > "$STATE/install.log" 2>&1
}
wait_container() {
    local i
    for i in $(seq 60); do
        if [ "$(curl -s --unix-socket "$SOCK" http://d/containers/web/json | python3 -c 'import json,sys; print(json.load(sys.stdin)["State"]["Running"])' 2>/dev/null)" = True ]; then echo running; return; fi
        sleep 2
    done
    echo stopped
}
show_log() { [ "$FAILED" = 0 ] || tail -n 20 "$1"; }
logins() {
    check "允許的帳號用密碼登入" "$(login alice alicepw)" alice
    check "密碼錯誤被拒" "$(login alice wrong | grep -c 'Permission denied')" 1
    check "不在允許群組的帳號不能登入" "$(login bob bobpw | grep -c '^bob$')" 0
    check "不在允許群組的帳號是被登入權限擋下" "$(journalctl -b --no-pager | grep -c 'Access denied for user bob' | sed 's/[1-9][0-9]*/1/')" 1
    check "允許的帳號可以 sudo" "$(login alice alicepw 'echo alicepw | sudo -S -p "" id -un')" root
}
before() {
    ldap_server
    check "測試用 LDAP 可以查詢" "$(ldapsearch -x -LLL -D uid=reader,ou=people,dc=example,dc=com -w readerpw -H ldapi:/// -b dc=example,dc=com uid=alice uid 2>/dev/null | grep -c '^uid: alice')" 1
    echo 'PasswordAuthentication yes' > /etc/ssh/sshd_config.d/00-test.conf
    systemctl restart ssh
    install_sssd
    check "install-sssd-ldap 結束碼" "$?" 0
    show_log "$STATE/install.log"
    logins
    bash "$REPO/onboard/docker-engine.sh" here > "$STATE/engine.log" 2>&1
    check "docker-engine here 結束碼" "$?" 0
    show_log "$STATE/engine.log"
    bash "$REPO/ldap/install-rootless-docker.sh" here > "$STATE/rootless.log" 2>&1
    check "install-rootless-docker here 結束碼" "$?" 0
    show_log "$STATE/rootless.log"
    login alice alicepw 'docker run -d --name web --restart=always busybox:1.37 sleep 1d' > "$STATE/run.log"
    check "使用者的 rootless 容器有在跑" "$(wait_container)" running
    show_log "$STATE/run.log"
}
after() {
    check "重開機後沒有登入，使用者服務與容器自己起來" "$(wait_container)" running
    bash "$REPO/ldap/install-rootless-docker.sh" check --user alice > "$STATE/check.log" 2>&1
    check "rootless check 結束碼" "$?" 0
    show_log "$STATE/check.log"
    logins
}
