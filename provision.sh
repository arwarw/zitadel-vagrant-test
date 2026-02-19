#!/usr/bin/env bash

echo "----------- setting up for ${TEST_DOMAIN}"

AUTH_DNS="auth.${TEST_DOMAIN}"
CA_DNS="ca.${TEST_DOMAIN}"
CA_PORT=9000
CA_NAME="test CA"

echo "----------- necessary debian packages "

export DEBIAN_FRONTEND="noninteractive"
apt update
apt -y install curl wget ca-certificates dnsmasq podman uidmap jwt openssl truststore vim gpg pwgen

echo "----------- configure local dnsmasq as system resolver to shadow ${TEST_DOMAIN}"

cat > /etc/dnsmasq.d/foo.conf <<EOF
listen-address=127.53.53.53
bind-interfaces

domain-needed
bogus-priv

server=8.8.8.8
server=8.8.4.4

# resolve www., auth. and whoami. in our test domain
address=/www.${TEST_DOMAIN}/${VM_IP}
address=/whoami.${TEST_DOMAIN}/${VM_IP}
address=/dashboard.${TEST_DOMAIN}/${VM_IP}
address=/${AUTH_DNS}/${VM_IP}
address=/${CA_DNS}/${VM_IP}

local=/${TEST_DOMAIN}/
domain=${TEST_DOMAIN}
EOF

systemctl enable dnsmasq
systemctl restart dnsmasq

cat > /etc/resolv.conf << EOF
nameserver 127.53.53.53
domain ${TEST_DOMAIN}
EOF

# prevent dhcp clients or resolvconf from messing things up
chattr +i /etc/resolv.conf

host -a www.${TEST_DOMAIN}
host -a whoami.${TEST_DOMAIN}
host -a $AUTH_DNS

echo "----------- setup step-ca as local ACME CA "

curl -fsSL https://packages.smallstep.com/keys/apt/repo-signing-key.gpg -o /etc/apt/keyrings/smallstep.asc
cat << EOF > /etc/apt/sources.list.d/smallstep.sources
Types: deb
URIs: https://packages.smallstep.com/stable/debian
Suites: debs
Components: main
Signed-By: /etc/apt/keyrings/smallstep.asc
EOF
apt-get update && apt-get -y install step-cli step-ca

useradd --system --user-group --home /etc/step-ca --shell /bin/false step

mkdir -p /etc/step-ca/config/
pwgen > /etc/step-ca/password.txt

cat <<EOF > /etc/systemd/system/step-ca.service
[Unit]
Description=step-ca service
Documentation=https://smallstep.com/docs/step-ca
Documentation=https://smallstep.com/docs/step-ca/certificate-authority-server-production
After=network-online.target
Wants=network-online.target
StartLimitIntervalSec=30
StartLimitBurst=3
ConditionFileNotEmpty=/etc/step-ca/config/ca.json
ConditionFileNotEmpty=/etc/step-ca/password.txt

[Service]
Type=simple
User=step
Group=step
Environment=STEPPATH=/etc/step-ca
WorkingDirectory=/etc/step-ca
ExecStart=/usr/bin/step-ca config/ca.json --password-file password.txt
ExecReload=/bin/kill --signal HUP $MAINPID
Restart=on-failure
RestartSec=5
TimeoutStopSec=30
StartLimitInterval=30
StartLimitBurst=3

; Process capabilities & privileges
AmbientCapabilities=CAP_NET_BIND_SERVICE
CapabilityBoundingSet=CAP_NET_BIND_SERVICE
SecureBits=keep-caps
NoNewPrivileges=yes

; Sandboxing
ProtectSystem=full
ProtectHome=true
RestrictNamespaces=true
RestrictAddressFamilies=AF_UNIX AF_INET AF_INET6
PrivateTmp=true
PrivateDevices=true
ProtectClock=true
ProtectControlGroups=true
ProtectKernelTunables=true
ProtectKernelLogs=true
ProtectKernelModules=true
LockPersonality=true
RestrictSUIDSGID=true
RemoveIPC=true
RestrictRealtime=true
SystemCallFilter=@system-service
SystemCallArchitectures=native
MemoryDenyWriteExecute=true
ReadWriteDirectories=/etc/step-ca/db

[Install]
WantedBy=multi-user.target
EOF

chown -R step:step /etc/step-ca

export STEPPATH="/etc/step-ca"
step ca init --password-file=/etc/step-ca/password.txt --name=${CA_NAME} --dns=${CA_DNS} --deployment-type=standalone --address=${VM_IP}:${CA_PORT} --issuer="https://${CA_DNS}:${CA_PORT}" --provisioner="certificates@${CA_DNS}"--acme
cp /etc/step-ca/certs/root_ca.crt /usr/local/share/ca-certificates/
update-ca-certificates
step ca provisioner add acme --type=ACME --root=/etc/step-ca/certs/root_ca.crt --ca-url=https://${CA_DNS}:${CA_PORT} --challenge=tls-alpn-01
chown -R step:step /etc/step-ca

systemctl daemon-reload
systemctl enable step-ca
systemctl start step-ca

echo "----------- setup traefik reverse proxy "

mkdir /srv/traefik

# FIXME: check if this path is right...
cp /etc/step-ca/certs/root_ca.crt /srv/traefik

# yes, this is insecure...
chmod -R a+rX /srv/traefik/

cd /etc/containers/systemd

cat > traefik.network <<EOF
[Network]
EOF

cat > traefik.container <<EOF
[Unit]
Description=Traefik proxy container
Wants=podman.service
After=podman.service
Wants=network-online.target
After=network-online.target

[Install]
WantedBy=default.target

[Container]
Image=docker.io/library/traefik:latest
ContainerName=traefik
AutoUpdate=registry
PublishPort=80:80
PublishPort=443:443
Network=traefik.network
Volume=%t/podman/podman.sock:/var/run/docker.sock
Volume=/srv/traefik:/certificates
Exec=   --providers.docker.exposedByDefault=false \\
        --global.checkNewVersion=false \\
        --global.sendAnonymousUsage=false \\
        --entrypoints.web.address=:80 \\
        --api.dashboard=true \\
        --log.level=INFO \\
        --accessLog \\
        --entrypoints.websecure.address=:443 \\
        --entrypoints.websecure.asDefault=true \\
	--entrypoints.websecure.http.tls.certresolver=acmeca \\
        --entrypoints.web.http.redirections.entrypoint.to=websecure \\
        --entrypoints.web.http.redirections.entrypoint.scheme=https \\
	--certificatesResolvers.acmeca.acme.email=certificates@${TEST_DOMAIN} \\
	--certificatesResolvers.acmeca.acme.storage=/certificates/acme.json \\
	--certificatesResolvers.acmeca.acme.tlsChallenge=true \\
	--certificatesResolvers.acmeca.acme.dnsChallenge=false \\
	--certificatesResolvers.acmeca.acme.httpChallenge=false \\
	--certificatesResolvers.acmeca.acme.caServer=https://${CA_DNS}:${CA_PORT}/acme/acme/directory

Environment=LEGO_CA_CERTIFICATES=/certificates/root_ca.crt

Label=traefik.enable=true
Label=traefik.http.routers.dashboard.rule=Host(\`dashboard.${TEST_DOMAIN}\`)
Label=traefik.http.routers.dashboard.service=api@internal

EOF

cat > traefikwhoami.container <<EOF
[Unit]
Description=Traefik whoami container
Wants=podman.service
After=podman.service
Wants=network-online.target
After=network-online.target

[Install]
WantedBy=default.target

[Container]
Image=docker.io/traefik/whoami:latest
ContainerName=traefikwhoami
Network=traefik.network
Label=traefik.enable=true
Label=traefik.http.routers.whoami.entryPoints=web,websecure
Label=traefik.http.routers.whami.rule=Host(\`whoami.${TEST_DOMAIN}\`)
EOF

systemctl daemon-reload
systemctl start traefik
systemctl start traefikwhoami

curl --verbose https://whoami.example.com/
curl --verbose https://www.example.com/

echo "----------- setup zitadel container "

for i in zitadel-masterkey zitadel-root-pw zitadel-postgres-admin-pw zitadel-postgres-user-pw ; do pwgen -s 32 | tr -d '\n' | podman secret create $i - ; done
for i in zitadel-masterkey zitadel-root-pw zitadel-postgres-admin-pw zitadel-postgres-user-pw ; do podman secret inspect --showsecret $i ; done 

useradd --system --user-group --home /srv/zitadel --shell /bin/false --add-subids-for-system zitadel
mkdir -p /etc/containers/systemd/user/zitadel/
mkdir -p /srv/zitadel/{postgres,pats}

openssl genrsa -traditional -out /srv/zitadel/pats/system-user-1.pem 2048
openssl rsa -in /srv/zitadel/pats/system-user-1.pem -outform PEM -pubout -out /srv/zitadel/pats/system-user-1.pub

PUB_BASE64=`base64 -w 0 < /srv/zitadel/pats/system-user-1.pub`

cat >/srv/zitadel/pats/defaults.yaml <<EOF
SystemAPIUsers:
  - system-user-1:
      KeyData: "${PUB_BASE64}"

EOF

# FIXME: dangerous, just for testing
chmod -R a+rwx /srv/zitadel/pats

cd /etc/containers/systemd/user/zitadel
cat > zitadel-login.network <<EOF
[Network]
EOF

cat > zitadel-postgres.network <<EOF
[Network]
Internal=true
EOF

cat > zitadel.container <<EOF
[Unit]
Description=Zitadel Web Auth
Wants=traefik.service
After=traefik.service
Wants=zitadel-postgres.service
After=zitadel-postgres.service
Wants=zitadel-login.service
Before=zitadel-login.service

[Install]
WantedBy=default.target

[Container]
Image=ghcr.io/zitadel/zitadel:latest
ContainerName=zitadel
AutoUpdate=registry
Network=traefik.network
Network=zitadel-postgres.network
Network=zitadel-login.network
SubUIDMap=zitadel
SubGIDMap=zitadel

Volume=/srv/zitadel/pats:/current-dir:rw

Environment=ZITADEL_EXTERNALDOMAIN=auth.${TEST_DOMAIN}
Secret=zitadel-masterkey,type=env,target=ZITADEL_MASTERKEY

Environment=ZITADEL_EXTERNALSECURE=true
Environment=ZITADEL_EXTERNALPORT=443
Environment=ZITADEL_TLS_ENABLED=false

# Postgres Database credentials
# The admin user must already exist in the database.
Environment=ZITADEL_DATABASE_POSTGRES_ADMIN_USERNAME=postgres
Secret=zitadel-postgres-admin-pw,type=env,target=ZITADEL_DATABASE_POSTGRES_ADMIN_PASSWORD
Environment=ZITADEL_DATABASE_POSTGRES_ADMIN_SSL_MODE=disable
# The zitadel user is created by the init job if it does not exist.
Environment=ZITADEL_DATABASE_POSTGRES_USER_USERNAME=zitadel
Secret=zitadel-postgres-user-pw,type=env,target=ZITADEL_DATABASE_POSTGRES_USER_PASSWORD
Environment=ZITADEL_DATABASE_POSTGRES_USER_SSL_MODE=disable
Environment=ZITADEL_DATABASE_POSTGRES_HOST=zitadel-postgres
Environment=ZITADEL_DATABASE_POSTGRES_PORT=5432
Environment=ZITADEL_DATABASE_POSTGRES_DATABASE=zitadel

# first instance login-client container credentials
Environment=ZITADEL_FIRSTINSTANCE_LOGINCLIENTPATPATH=/current-dir/login-client.pat
Environment=ZITADEL_FIRSTINSTANCE_ORG_LOGINCLIENT_MACHINE_USERNAME=login-client
Environment="ZITADEL_FIRSTINSTANCE_ORG_LOGINCLIENT_MACHINE_NAME=Automatically Initialized IAM_LOGIN_CLIENT"
Environment=ZITADEL_FIRSTINSTANCE_ORG_LOGINCLIENT_PAT_EXPIRATIONDATE='2039-01-01T00:00:00Z'

# default URLs
Environment=ZITADEL_DEFAULTINSTANCE_FEATURES_LOGINV2_REQUIRED=true
Environment=ZITADEL_DEFAULTINSTANCE_FEATURES_LOGINV2_BASEURI=https://auth.${TEST_DOMAIN}/ui/v2/login
Environment=ZITADEL_OIDC_DEFAULTLOGINURLV2=https://auth.${TEST_DOMAIN}/ui/v2/login/login?authRequest=
Environment=ZITADEL_OIDC_DEFAULTLOGOUTURLV2=https://auth.${TEST_DOMAIN}/ui/v2/login/logout?post_logout_redirect=
Environment=ZITADEL_SAML_DEFAULTLOGINURLV2=https://auth.${TEST_DOMAIN}/ui/v2/login/login?samlRequest=

# First instance automation user credentials
Environment=ZITADEL_FIRSTINSTANCE_PATPATH=/current-dir/admin.pat
Environment=ZITADEL_FIRSTINSTANCE_ORG_MACHINE_MACHINE_USERNAME=admin
Environment="ZITADEL_FIRSTINSTANCE_ORG_MACHINE_MACHINE_NAME=Automatically Initialized IAM_OWNER"
Environment=ZITADEL_FIRSTINSTANCE_ORG_MACHINE_PAT_EXPIRATIONDATE=2029-01-01T00:00:00Z

# First instance config
Environment="ZITADEL_FIRSTINSTANCE_ORG_NAME=ZITADEL"
Environment=ZITADEL_FIRSTINSTANCE_ORG_HUMAN_PASSWORDCHANGEREQUIRED=false
Environment=ZITADEL_FIRSTINSTANCE_ORG_HUMAN_USERNAME=root
Environment=ZITADEL_FIRSTINSTANCE_ORG_HUMAN_EMAIL_ADDRESS=root@localhost
Environment=ZITADEL_FIRSTINSTANCE_ORG_HUMAN_EMAIL_VERIFIED=true
Secret=zitadel-root-pw,type=env,target=ZITADEL_FIRSTINSTANCE_ORG_HUMAN_PASSWORD

# needed so pwgen -s works for initial passwords. pwgen -sy would break due to quoting issues.
Environment=ZITADEL_DEFAULTINSTANCE_PASSWORDCOMPLEXITYPOLICY_HASSYMBOL=false
Environment=ZITADEL_DEFAULTINSTANCE_PASSWORDCOMPLEXITYPOLICY_MINLENGTH=10
Environment=ZITADEL_DEFAULTINSTANCE_RESTRICTIONS_DISALLOWPUBLICORGREGISTRATION=true
Environment=ZITADEL_DEFAULTINSTANCE_LOGINPOLICY_ALLOWREGISTER=false

# Uncomment for debugging
Environment=ZITADEL_LOG_LEVEL=debug     
Environment=ZITADEL_LOGSTORE_ACCESS_STDOUT_ENABLED=true

Exec=start-from-init --masterkeyFromEnv --tlsMode external --config /current-dir/defaults.yaml

Label=traefik.enable=true
Label=traefik.http.routers.zitadel-adm.service=zitadel-adm
Label="traefik.http.routers.zitadel-adm.rule=Host(\`auth.${TEST_DOMAIN}\`)&&(!PathPrefix(\`/ui/v2/login\`))"
Label=traefik.http.routers.zitadel-adm.tls.certresolver=acmeca
Label=traefik.http.services.zitadel-adm.loadbalancer.server.url=h2c://zitadel:8080
Label=traefik.http.services.zitadel-adm.loadbalancer.passHostHeader=true
EOF

cat >zitadel-postgres.container <<EOF
[Unit]
Description=PostgreSQL database for Zitadel
Wants=podman.service
After=podman.service

[Container]
# version 17 because zitadel has a bug that is incompatible with v18 or :latest atm.
# https://github.com/zitadel/zitadel/issues/10712
Image=docker.io/library/postgres:17
ContainerName=zitadel-postgres
AutoUpdate=registry
Network=zitadel-postgres.network
User=postgres
UserNS=keep-id

Environment=POSTGRES_USER=postgres
Environment=POSTGRES_DB=zitadel
Secret=zitadel-postgres-admin-pw,type=env,target=POSTGRES_PASSWORD

Volume=/srv/zitadel/postgres:/var/lib/postgresql

HealthCmd=pg_isready -d zitadel -U postgres
HealthInterval=10s
HealthTimeout=30s
HealthRetries=5
HealthStartPeriod=20s
Notify=healthy
EOF

cat >zitadel-login.container <<EOF
[Unit]
Description=Zitadel Web Auth Login
Wants=traefik.service
After=traefik.service

[Container]
Image=ghcr.io/zitadel/zitadel-login:latest
ContainerName=zitadel-login
AutoUpdate=registry
Network=zitadel-login.network
Network=traefik.network
SubUIDMap=zitadel
SubGIDMap=zitadel

Volume=/srv/zitadel/pats:/current-dir:ro

Environment=ZITADEL_API_URL=http://zitadel:8080
Environment=NEXT_PUBLIC_BASE_PATH=/ui/v2/login
Environment=ZITADEL_SERVICE_USER_TOKEN_FILE=/current-dir/login-client.pat
# wtf? FIXME?
Environment=CUSTOM_REQUEST_HEADERS=Host:auth.${TEST_DOMAIN}

Label=traefik.enable=true
Label=traefik.http.routers.zitadel-login.service=zitadel-login
Label="traefik.http.routers.zitadel-login.rule=(Host(\`auth.${TEST_DOMAIN}\`)&&PathPrefix(\`/ui/v2/login\`))
Label=traefik.http.routers.zitadel-login.tls.certresolver=acmeca
Label=traefik.http.services.zitadel-login.loadBalancer.server.url=http://zitadel-login:3000
Label=traefik.http.services.zitadel-login.loadBalancer.passHostHeader=true
EOF

systemctl daemon-reload
systemctl start zitadel

echo "----------- try zitadel system api request"

echo -n ${TEST_DOMAIN} > /srv/zitadel/domain.txt
mkdir -p /root/bin/
cat >/root/bin/zitadel-sysapi-request.sh <<'EOF'
#!/bin/bash -x

PUBKEY=/srv/zitadel/pats/system-user-1.pub
PRIVKEY=/srv/zitadel/pats/system-user-1.pem
ALG=RS256
USER=system-user-1
TEST_DOMAIN=`cat /srv/zitadel/domain.txt`
URL="https://auth.${TEST_DOMAIN}"
CURLURL="https://auth.${TEST_DOMAIN}"

CLAIMS="{\"iss\":\"${USER}\",\"sub\":\"${USER}\",\"aud\":\"${URL}\",\"iat\":`date +%s --date='now'`,\"exp\":`date +%s --date='next hour'`}"
JWT=`echo ${CLAIMS} | jwt -sign - -alg ${ALG} -key ${PRIVKEY}`

# broken, don't trust. https://github.com/zitadel/zitadel/issues/7937#issuecomment-3082244785
# JWT=`/usr/local/bin/zitadel-tools key2jwt --audience=${CURLURL} --key=${PRIVKEY} --issuer=${USER}`

echo ${JWT} | jwt -key ${PUBKEY} -alg ${ALG} -verify - -debug || exit 205

curl --request POST \
  --url ${CURLURL}/system/v1/instances/_search \
  --header "Authorization: Bearer ${JWT}" \
  --header 'Content-Type: application/json'
EOF

chmod a+x /root/bin/zitadel-sysapi-request.sh

/root/bin/zitadel-sysapi-request.sh

# wait for everything to initialize properly...
sleep 15
/root/bin/zitadel-sysapi-request.sh

