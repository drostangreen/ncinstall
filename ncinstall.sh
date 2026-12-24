#!/usr/bin/env bash

. /etc/os-release
[ -f .env ] && source .env

TIMEZONE=$(timedatectl show --property=Timezone --value)  

# Log verbosity options - Default to INFO
LOG_LEVEL="${LOG_LEVEL:-INFO}"
LOG_FILE="./output_ncinstall_$(date +%Y%m%d_%H%M%S).log"

# PHP Version
VERSION_NUMBER="${VERSION_NUMBER:-8.5}"

# Webserver Vars
SERVERNAME="${SERVERNAME:-nextcloud.example.com}"
SSL_DAYS="${SSL_DAYS:-3650}"
ROOT_DIR="${ROOT_DIR:-/var/www/html}"
KEY_PATH=/etc/ssl/private
CERT_PATH=/etc/ssl/certs

# MariaDB/MySQL Vars
DB_NAME="${DB_NAME:-nextclouddb}"
DB_USER="${DB_USER:-dbadmin}"
DB_PASS="${DB_PASS:-password}"
DB_ROOT_PASS="${DB_ROOT_PASS:-password}"

# Nextcloud
NC_USER="${NC_USER:-ncadmin}"
NC_PASS="${NC_PASS:-password}"
LOG_DIR="${LOG_DIR:-/var/log/nextcloud}"
NCDATA_DIR="${NCDATA_DIR:-$ROOT_DIR/nextcloud/data}"

# Defaults for optional upgrades
CACHING=false
FAIL2BAN=false
SETUP_FIREWALL=false

exec 3>&1
exec 1>>"$LOG_FILE" 2> >(tee -a "$LOG_FILE" >&3)
set -Ee

Help(){
    echo "Setups up Nextcloud" >&3
    echo >&3
    echo "Default options: ssl validity days of 3650" >&3
	echo "                 Diffie-Hellman Parameter size 2048" >&3
    echo "options:" >&3
    echo "-a | --apache                    sets apache as the web server" >&3
    echo "-n | --nginx                     sets nginx as the web server" >&3
    echo "-d | --dhparam-file   [ SIZE ]   create Diffie-Hellman Parameter key" >&3
	echo "                                    *OPTIONAL* 4096 bit key is possible" >&3
	echo "                                    *WARNING* this can take a long time" >&3
	echo "-c | --caching                   *OPTIONAL* Setup caching for performance" >&3
	echo "-f | --fail2ban                  *OPTIONAL* Setup fail2ban for security" >&3
	echo "--firewall [ ufw | firewalld]    Setup defaults based on distro if no option selected" >&3
    echo "-s | --ssl-valid-days [ DAYS ]   set the days for ssl validity" >&3
    echo "-h | --help					   show help" >&3
}

Error(){
    local exit_code=$?
    local line_number=$1
    local failed_command="$BASH_COMMAND"
    # FUNCNAME[1] gets the caller function; defaults to "main script" if not inside a function
    local failed_function="${FUNCNAME[1]:-main script}"
    
    {
        echo -e "$(date '+%Y-%m-%d %T') Error: Info below"
        echo "=========================================="
        echo "Failed in:      $failed_function()"
        echo "Line number:    $line_number"
        echo "Command:        $failed_command"
        echo "Exit code:      $exit_code"
        echo "=========================================="
    } | tee -a "$LOG_FILE" >&3
}
trap 'Error $LINENO' ERR

cleanup(){
	exec 1>&3 2>&1
    exec 3>&-
}
trap cleanup EXIT

declare -A LEVELS=([DEBUG]=0 [INFO]=1 [WARN]=2 [ERROR]=3)

log() {
  local level="$1"; shift
  (( LEVELS[$level] >= LEVELS[$LOG_LEVEL] )) || return 0
  printf '%s [%s] %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$level" "$*" >&2
}

systemd_timer(){
	local SYSTEMD_PATH=/etc/systemd/system

	log "INFO" "Begin systemd timer setup"
	log "DEBUG" "Create .service systemd unit"; cat <<- EOF > $SYSTEMD_PATH/nextcloudcron.service
	[Unit]
	Description=Nextcloud cron.php job

	[Service]
	User=$WEB_USER
	ExecCondition=php -f $ROOT_DIR/occ status -e
	ExecStart=/usr/bin/php -f $ROOT_DIR/cron.php
	KillMode=process
	EOF

	log "DEBUG" "Create .timer systemd unit"; cat <<- EOF > $SYSTEMD_PATH/nextcloudcron.timer
	[Unit]
	Description=Run Nextcloud cron.php every 5 minutes

	[Timer]
	OnBootSec=5min
	OnUnitActiveSec=5min
	Unit=nextcloudcron.service

	[Install]
	WantedBy=timers.target
	EOF

	service_status nextcloudcron.timer
	log "INFO" "Systemd timer setup complete"
}

bak_file(){
	[ -f $1.bak ] || { log "DEBUG" "Backing up $1 to $1.bak"; cp $1 $1.bak; }
}

pkg_install(){
	log "INFO" "Updating Repos"; $PKG_MGR update -y
	if [[ "$@" ]]; then
		log "INFO" "Installing Packages: $@"; $PKG_MGR install -y $@
		log "INFO" "Packages Installed"
	fi
}

service_status(){
	if systemctl is-active --quiet "$1" ; then
		log "DEBUG" "$1 service already running. Restart $1 service"; systemctl restart "$1" >/dev/null 2>&1
	else
    	log "DEBUG" "Enable and start $1 service"; systemctl enable --now "$1" >/dev/null 2>&1
	fi
}

base_php(){
    log "INFO" "Start install of PHP and related packages"
	if [[ $ID == "debian" ]]; then
		[ ! -f /etc/apt/sources.list.d/sury-php.list ] && { log "INFO" "Adding Sury repo for Debian PHP"; echo "deb https://packages.sury.org/php/ $VERSION_CODENAME main" > /etc/apt/sources.list.d/sury-php.list ; }
		[ ! -f /etc/apt/trusted.gpg.d/sury-keyring.gpg ] && { log "DEBUG" "Adding GPG key for Sury repo"; curl -fsSL  https://packages.sury.org/php/apt.gpg |  gpg --dearmor -o /etc/apt/trusted.gpg.d/sury-keyring.gpg ; }
    elif [[ $ID != "fedora" ]]; then
        log "INFO" "Add Remis repo for PHP"; dnf install -y https://rpms.remirepo.net/enterprise/remi-release-${VERSION_ID%%.*}.rpm
    elif [[ $ID == "fedora" ]]; then   
        log "INFO" "Add Remis repo for PHP"; dnf -y install http://rpms.remirepo.net/fedora/remi-release-$VERSION_ID.rpm
    fi

	[[ $ID_LIKE == "rhel centos fedora" ]] && { log "DEBUG" "Setting PHP to version $VERSION_NUMBER for redhat"; dnf module enable php:remi-$VERSION_NUMBER -y ; }
	[[ $ID_LIKE == "rhel centos fedora" ]] && [[ ${VERSION_ID%%.*} -lt 10 ]] && { log "DEBUG" "Setting mariadb to 10.11"; dnf module enable mariadb:10.11 -y ; }
	pkg_install $WEBSERVER ${BASE_PACKAGES[*]}
}

php_config(){
    # configure php ini file, set normal params then setup for memcache
	log "INFO" "PHP configuration start"
	[ -f /etc/php.d/10-opcache.ini ] && OPCACHE_FILE=/etc/php.d/10-opcache.ini || OPCACHE_FILE=$PHP_PATH/php.ini

    bak_file $PHP_PATH/php.ini
	log "DEBUG" "Modify php.ini file"; sed -i "s|^memory_limit = .*|memory_limit = 512M|;s|^upload_max_filesize = .*|upload_max_filesize = 500M|;s|^post_max_size = .*|post_max_size = 500M|;s|^max_execution_time = .*|max_execution_time = 300|;s|\;date.timezone =|date.timezone = $TIMEZONE|" $PHP_PATH/php.ini
    sed -i "s|^;opcache\.enable=.*|opcache\.enable=1|;s|^;opcache\.interned_strings_buffer=.*|opcache\.interned_strings_buffer=20|;s|^;opcache\.max_accelerated_files=.*|opcache\.max_accelerated_files=10000|;s|^;opcache\.memory_consumption=.*|opcache.memory_consumption=128|;s|^;opcache\.save_comments=.*|opcache.save_comments=1|;s|^;opcache\.revalidate_freq=.*|opcache.revalidate_freq=1|;s|^;open_basedir.*|open_basedir = $ROOT_DIR:$LOG_DIR:/dev/urandom:/tmp|" $OPCACHE_FILE
	# configure php-fpm.ini
	bak_file $FPM_PATH/www.conf
	log "DEBUG" "Set the $WEB_USER as the user of the PHP-FPM service"; sed -i "s|^user.*|user = $WEB_USER|;s|^group.*|group = $WEB_USER|" $FPM_PATH/www.conf
	log "DEBUG" "Modify www.conf file"; sed -i '/env\[/s/^;//g' $FPM_PATH/www.conf
    sed -i 's|pm\.max_children =.*|pm\.max_children = 120|;s|pm\.start_servers =.*|pm\.start_servers = 12|;s|pm\.min_spare_servers =.*|pm\.min_spare_servers = 6|;s|pm\.max_spare_servers =.*|pm\.max_spare_servers = 18|' $FPM_PATH/www.conf
	if [[ $ID_LIKE == "rhel centos fedora" ]]; then
		log "DEBUG" "Create directories for nginx php session data"
		mkdir -p /var/lib/php/nginx/{session,wsdlcache,opcache}
		chown -R root:$WEB_USER /var/lib/php/nginx
		chmod -R 770 /var/lib/php/nginx
		sed -i "s|^php_value\[session\.save_path\].*|php_value\[session\.save_path\]   = /var/lib/php/nginx/session|;s|^php_value\[soap\.wsdl_cache_dir\].*|php_value\[soap\.wsdl_cache_dir\] = /var/lib/php/nginx/wsdlcache|;s|^;php_value\[opcache\.file_cache\].*|php_value\[opcache\.file_cache\]  = /var/lib/php/nginx/opcache|" $FPM_PATH/www.conf
	fi
	log "INFO" "PHP configuration complete"
}

nextcloud_install(){
    [ -d $ROOT_DIR ] || { log "DEBUG" "$ROOT_DIR missing."; mkdir -p $ROOT_DIR; }
	
	log "INFO" "Installing Nextcloud"; wget -qP /tmp https://download.nextcloud.com/server/releases/latest.zip
    log "DEBUG" "Unzipping archive into /tmp "; unzip -q /tmp/latest.zip -d $ROOT_DIR && rm /tmp/latest.zip
    ROOT_DIR=$ROOT_DIR/nextcloud
    log "DEBUG" "Create Data Directory"; mkdir $NCDATA_DIR
    log "DEBUG" "set $WEB_USER as owner of $ROOT_DIR"; chown -R $WEB_USER:$WEB_USER $ROOT_DIR
    log "DEBUG" "Set 750 permission for subdirectories of $ROOT_DIR"; find $ROOT_DIR/ -type d -exec chmod 750 {} \;
	log "DEBUG" "Set 640 permission for files in $ROOT_DIR"; find $ROOT_DIR/ -type f -exec chmod 640 {} \;
	log "INFO" "Nextcloud installed at $ROOT_DIR"
}

ssl_create(){
	[ ! -d $KEY_PATH ] && [[ $ID_LIKE == "rhel centos fedora" ]] && { ln -s /etc/pki/tls/private $KEY_PATH; log "DEBUG" "Create folder to store private key"; }
	
	# Generate Self Signed Certs, Uncomment to create a Diffie Helman
    log "INFO" "Create self signed certificate"; openssl req -quiet -newkey rsa:4096 -x509 -sha256 -days $SSL_DAYS -nodes -out $CERT_PATH/nextcloudcrt.pem -keyout $KEY_PATH/nextcloud.key -subj "/C=US/CN=$SERVERNAME"
    if [ "$DHPARAM" == true ]; then
		log "DEBUG" "Diffie-Hellman Parameter key created"; openssl dhparam -out $CERT_PATH/dhparam.pem -quiet $DHPARAM_SIZE & 
		DH_PID=$!
	fi
	log "INFO" "Self Signed Certificate created and complete"
}

fail2ban_setup(){
    # Create Filter
	log "INFO" "Start Fail2Ban setup"
	log "DEBUG" "Create Fail2Ban filter"; cat <<- EOF > /etc/fail2ban/filter.d/nextcloud.conf
	[Definition]
	groupsre = (?:(?:,?\s*"\w+":(?:"[^"]+"|\w+))*)
	failregex = ^\{%(_groupsre)s,?\s*"remoteAddr":"<HOST>"%(_groupsre)s,?\s*"message":"Login failed:
                ^\{%(_groupsre)s,?\s*"remoteAddr":"<HOST>"%(_groupsre)s,?\s*"message":"Trusted domain error.
	datepattern = ,?\s*"time"\s*:\s*"%%Y-%%m-%%d[T ]%%H:%%M:%%S(%%z)?"
	EOF

	# Create Jail
	log "DEBUG" "Create Fail2Ban jail"; cat <<- EOF > /etc/fail2ban/jail.d/nextcloud.local
	[nextcloud]
	backend = auto
	enabled = true
	port = 80,443
	protocol = tcp
	filter = nextcloud
	maxretry = 3
	bantime = 86400
	findtime = 43200
	logpath = $LOG_DIR/nextcloud.log
	EOF

    # Add logging
    grep -q "\ 'logfile' => '$LOG_DIR/nextcloud.log'," $ROOT_DIR/config/config.php || { log "DEBUG"  "Setup Fail2Ban logging"; sed -i "$ i\ \ 'logfile' => '$LOG_DIR/nextcloud.log',\n\ \ 'loglevel' => 2," $ROOT_DIR/config/config.php; }

	if [ ! -d $LOG_DIR ]; then
		log "DEBUG" "Mising $LOG_DIR... Creating"
		mkdir $LOG_DIR
		chown $WEB_USER:$WEB_USER $LOG_DIR
	fi

    if [[ $ID == "debian" ]]; then
        log "DEBUG" "Adding Debian sshd_backend to Fail2Ban paths"; echo "sshd_backend = systemd" >> /etc/fail2ban/paths-debian.conf
    fi
	
	service_status fail2ban
    log "INFO" "Fail2ban setup complete"
}

caching(){
    log "INFO" "Start setup Caching/Redis in $ROOT_DIR/config/config.php"
	log "DEBUG" "Add memcache options to $ROOT_DIR/config/config.php"; sed -i  "$ i\ \ 'memcache.local' => ""'\\\\OC\\\\Memcache\\\\APCu'"",\n\ \ 'memcache.distributed' => ""'\\\\OC\\\\Memcache\\\\Redis'"",\n\ \ 'memcache.locking' => ""'\\\\OC\\\\Memcache\\\\Redis'""," $ROOT_DIR/config/config.php
    log "DEBUG" "Add redis options to $ROOT_DIR/config/config.php"; sed -i  "$ i\ \ 'redis' => [\n\t 'host' => ""'localhost'"",\n\t 'port' => ""6379"",\n  ]""," $ROOT_DIR/config/config.php

	service_status redis

	log "INFO" "Caching/Redis setup complete"
}

mysql_setup(){
	log "INFO" "Start MariaDB setup"
	
	log "DEBUG" "Update my.cnf options"
	if [[ $ID_LIKE == "debian" ]] || [[ $ID == "debian" ]]; then
        local CNF_FILE=/etc/mysql/mariadb.conf.d/50-server.cnf
		local SEARCH='\[mariadbd\]'
    elif [[ $ID_LIKE == "rhel centos fedora" ]]; then
        local CNF_FILE=/etc/my.cnf.d/mariadb-server.cnf
		local SEARCH='\[mysqld\]'
    fi

	bak_file $CNF_FILE
	sed -i "/$SEARCH/a slow_query_log = ON\nlong_query_time = 2\ninnodb_log_file_size = 256M" $CNF_FILE
	service_status mariadb
	
	log "DEBUG" "Run through mariadb-secure-install"; mysql -sfu root <<-EOF
	-- Set root password
	ALTER USER 'root'@'localhost' IDENTIFIED BY '${DB_ROOT_PASS}';
	-- Remove anonymous users
	DROP USER IF EXISTS ''@'localhost';
	DROP USER IF EXISTS ''@'%';
	-- Delete remote root capabilities
	DROP USER IF EXISTS 'root'@'%';
	-- Remove database 'test'
	DROP DATABASE IF EXISTS test;
	-- Remove lingering 'test' database permissions
	DELETE FROM mysql.db WHERE Db='test' OR Db='test\\_%';
	FLUSH PRIVILEGES;
	EOF

	log "DEBUG" "Create database and user"; mysql --user=root --password=$DB_ROOT_PASS <<-EOF
	CREATE DATABASE ${DB_NAME};
	CREATE USER '${DB_USER}'@'localhost' IDENTIFIED BY '${DB_PASS}';
	GRANT ALL ON ${DB_NAME}.* TO '${DB_USER}'@'localhost';
	FLUSH PRIVILEGES;
	EOF

	log "INFO" "MariaDB Setup complete"
}

nc_unattended_install(){
	log "INFO" "Nextcloud unattended install start"
	sudo -E -u $WEB_USER php $ROOT_DIR/occ maintenance:install \
	--database mysql --database-name $DB_NAME \
	--database-user $DB_USER --database-pass $DB_PASS \
	--database-host localhost --data-dir $NCDATA_DIR \
	--admin-user $NC_USER --admin-pass $NC_PASS

	bak_file $ROOT_DIR/config/config.php
	log "DEBUG" "Add default_phone_region and maintenance_window_start options to $ROOT_DIR/config/config.php"; sed -i "$ i\ \ 'default_phone_region' => 'US',\n\ \ 'maintenance_window_start' => '6',\n\ \ 'serverid' => '0'," $ROOT_DIR/config/config.php
	log "DEBUG" "Add the server name as trusted domain: $SERVERNAME"; sed -i "/0 => 'localhost',/a\\    1 => '$SERVERNAME'," $ROOT_DIR/config/config.php

	log "INFO" "Nextcloud unattended install complete"
}

selinux_config(){
    log "INFO" "SELinux configuration start"
	semanage fcontext -a -t httpd_sys_rw_content_t "$NCDATA_DIR(/.*)?"
	semanage fcontext -a -t httpd_sys_rw_content_t "$ROOT_DIR/config(/.*)?"
    semanage fcontext -a -t httpd_sys_rw_content_t "$ROOT_DIR/apps(/.*)?"
    semanage fcontext -a -t httpd_sys_rw_content_t "$ROOT_DIR/.htaccess"
    semanage fcontext -a -t httpd_sys_rw_content_t "$ROOT_DIR/.user.ini"
    semanage fcontext -a -t httpd_sys_rw_content_t "$ROOT_DIR/3rdparty/aws/aws-sdk-php/src/data/logs(/.*)?"

    restorecon -R "$ROOT_DIR"
	restorecon -R "$NCDATA_DIR"

    setsebool -P httpd_can_network_connect on
    setsebool -P httpd_execmem 1
	setsebool -P httpd_can_sendmail on

	if [[ $WEBSERVER == "nginx" ]]; then
		log "DEBUG" "Additional SELinux configuration for nginx"
		sed -i "s|user =.*|user = $WEB_USER|;s|group =.*|group = $WEB_USER|" $FPM_PATH/www.conf
		chgrp -R $WEB_USER /var/lib/php/{opcache,session,wsdlcache}
		selinux_config
		setfacl -R -m u:nginx:rwx /var/lib/php/opcache/
		setfacl -R -m u:nginx:rwx /var/lib/php/session/
		setfacl -R -m u:nginx:rwx /var/lib/php/wsdlcache
		log "DEBUG" "SELinux for Nginx config complete"
	fi

	log "INFO" "SELinux configuration complete"
}

firewall_config(){
    local -A SERVICES=(
    [http]="80"
    [https]="443"
    )
	[ -n "$SSH_CLIENT" ] && SERVICES+=([ssh]="22/tcp")

	[ $FIREWALL == 'ufw' ] && { log "INFO" "Setting up UFW as firewall"; ufw_setup ${SERVICES[@]}; }
	[ $FIREWALL == 'firewalld' ] && { log "INFO" "Setting up FirewallD as firewall"; firewalld_setup ${!SERVICES[@]}; }
}

ufw_setup(){
	for port in "$@"; do
		ufw allow $port
	done
    if sudo ufw status | grep -qw "inactive"; then 
        ufw default deny incoming
        ufw default allow outgoing
        ufw enabled
		log "INFO" "UFW Enabled"
    fi
}

firewalld_setup(){
	service_status firewalld
	for service in "$@"; do
		firewall-cmd --permanent --zone=public --add-service=$service
	done
}

nginx_setup(){
	log "INFO" "Nginx setup start"

	if ! grep -Eq 'application/javascript[[:space:]]+js[[:space:]]+mjs;' /etc/nginx/mime.types; then
		bak_file /etc/nginx/mime.types
		sed -i 's/\bjs\b/& mjs/' /etc/nginx/mime.types
	fi

	log "DEBUG" "Create nginx config"; cat <<- EOF > /etc/nginx/conf.d/nextcloud.conf
	upstream php-handler {
	    server unix:$PHP_SOCK_PATH;
	    # server 127.0.0.1:9000;
	}
	map \$arg_v \$asset_immutable {
	    "" "";
	    default "immutable";
	}
	server {
	    listen 80;
	    listen [::]:80;
	    server_name $SERVERNAME ;
	    return 301 https://\$server_name\$request_uri;
	}
	server {
	    listen 443      ssl http2;
	    listen [::]:443 ssl http2;
	    server_name $SERVERNAME ;
	    root $ROOT_DIR;
	    ssl_certificate     $CERT_PATH/nextcloudcrt.pem ;
	    ssl_certificate_key $KEY_PATH/nextcloud.key ;
	    #ssl_dhparam 		 $CERT_PATH/dhparam.pem ;
	    client_max_body_size 512M;
	    client_body_timeout 300s;
	    fastcgi_buffers 64 4K;
	    gzip on;
	    gzip_vary on;
	    gzip_comp_level 4;
	    gzip_min_length 256;
	    gzip_proxied expired no-cache no-store private no_last_modified no_etag auth;
	    gzip_types application/atom+xml application/javascript application/json application/ld+json application/manifest+json application/rss+xml application/vnd.geo+json application/vnd.ms-fontobject application/wasm application/x-font-ttf application/x-web-app-manifest+json application/xhtml+xml application/xml font/opentype image/bmp image/svg+xml image/x-icon text/cache-manifest text/css text/plain text/vcard text/vnd.rim.location.xloc text/vtt text/x-component text/x-cross-domain-policy;
	    client_body_buffer_size 512k;
	    add_header Strict-Transport-Security            "max-age=63072000"  always;
	    add_header Referrer-Policy                      "no-referrer"       always;
	    add_header X-Content-Type-Options               "nosniff"           always;
	    add_header X-Download-Options                   "noopen"            always;
	    add_header X-Frame-Options                      "SAMEORIGIN"        always;
	    add_header X-Permitted-Cross-Domain-Policies    "none"              always;
	    add_header X-Robots-Tag                         "noindex, nofollow" always;
	    add_header X-XSS-Protection                     "1; mode=block"     always;
	    fastcgi_hide_header X-Powered-By;
	    index index.php index.html /index.php\$request_uri;
	    location = / {
	        if ( \$http_user_agent ~ ^DavClnt ) {
	            return 302 /remote.php/webdav/\$is_args\$args;
	        }
	    }
	    location = /robots.txt {
	        allow all;
	        log_not_found off;
	        access_log off;
	    }
	    location ^~ /.well-known {
	        location = /.well-known/carddav { return 301 /remote.php/dav/; }
	        location = /.well-known/caldav  { return 301 /remote.php/dav/; }
	        location /.well-known/acme-challenge    { try_files \$uri \$uri/ =404; }
	        location /.well-known/pki-validation    { try_files \$uri \$uri/ =404; }
	        return 301 /index.php\$request_uri;
	    }
	    location ~ ^/(?:build|tests|config|lib|3rdparty|templates|data)(?:$|/)  { return 404; }
	    location ~ ^/(?:\.|autotest|occ|issue|indie|db_|console)                { return 404; }
	    location ~ \.php(?:$|/) {
	        # Required for legacy support
	        rewrite ^/(?!index|remote|public|cron|core\/ajax\/update|status|ocs\/v[12]|updater\/.+|oc[ms]-provider\/.+|.+\/richdocumentscode\/proxy) /index.php$request_uri;
	        fastcgi_split_path_info ^(.+?\.php)(/.*)$;
	        set \$path_info \$fastcgi_path_info;
	        try_files \$fastcgi_script_name =404;
	        include fastcgi_params;
	        fastcgi_param SCRIPT_FILENAME \$document_root\$fastcgi_script_name;
	        fastcgi_param PATH_INFO \$path_info;
	        fastcgi_param HTTPS on;
	        fastcgi_param modHeadersAvailable true;
	        fastcgi_param front_controller_active true;
	        fastcgi_pass php-handler;
	        fastcgi_intercept_errors on;
	        fastcgi_request_buffering off;
	        fastcgi_max_temp_file_size 0 ;
	    }
	    location ~ \.(?:css|js|mjs|svg|gif|png|jpg|ico|wasm|tflite|map)$ {
	        try_files \$uri /index.php\$request_uri;
	        add_header Cache-Control "public, max-age=15778463, \$asset_immutable";
	        access_log off;     # Optional: Don't log access to assets
	    }
	    location ~ \.wasm$ {
	        default_type application/wasm;
	    }
	    location ~ \.woff2?$ {
	        try_files \$uri /index.php\$request_uri;
	        expires 7d;
	        access_log off ;
	    }        
	    location /remote {
	        return 301 /remote.php\$request_uri;
	    }
	    location / {
	        try_files \$uri \$uri/ /index.php\$request_uri;
	    }
	}
	EOF

	php_config
	
	if [ "$DHPARAM" == true ]; then
		log "INFO" "Waiting for DHPARAM file to be created"; wait "$DH_PID"
		sed -i '/ssl_dhparam.*/s/#//g' /etc/nginx/conf.d/nextcloud.conf
	fi
	
	service_status $FPM_PACKAGE
	service_status nginx
	log "INFO" "Nginx setup complete"
}

apache_setup(){
    log "INFO" "Apache configuration start"
	log "DEBUG" "Create Apache site config"; cat <<- EOF > $APACHE_site_dir/nextcloud.conf
	<VirtualHost *:80>
	    DocumentRoot $ROOT_DIR
	    ServerName $SERVERNAME
	    Redirect permanent / https://$SERVERNAME
	</VirtualHost>

	<VirtualHost *:443>
	    ServerName $SERVERNAME
	    DocumentRoot $ROOT_DIR

	    SSLEngine on
	    SSLCertificateFile $CERT_PATH/nextcloudcrt.pem
	    SSLCertificateKeyFile $KEY_PATH/nextcloud.key

	    <Directory $ROOT_DIR>
	        Options +FollowSymlinks
	        AllowOverride All
	        Require all granted
	            <IfModule mod_dav.c>
	            Dav off
	            </IfModule>
	        SetEnv HOME $ROOT_DIR
	        SetEnv HTTP_HOME $ROOT_DIR
	    </Directory>

	    <IfModule mod_headers.c>
	        Header always set Strict-Transport-Security "max-age=15552000; includeSubDomains"
	    </IfModule>

	    ErrorLog ${WEBSERVER_LOG_DIR}/error.log
	    CustomLog ${WEBSERVER_LOG_DIR}/access.log combined
	</VirtualHost>
	EOF

    php_config


    if [[ $ID_LIKE == "debian" ]] || [[ $ID == "debian" ]]; then
        #enable apache virtual host if debian based
        log "DEBUG" "Disable default site"; a2dissite 000-default.conf
        log "DEBUG" "Enable nextcloud.conf"; a2ensite nextcloud.conf
        log "DEBUG" "Enable apache modules"; a2enmod rewrite headers env dir mime ssl mpm_event proxy_fcgi setenvif
        log "DEBUG" "Enable apache fpm modules"; a2enconf php$VERSION_NUMBER-fpm
        phpenmod bcmath gmp imagick intl
    elif [[ $ID_LIKE == "rhel centos fedora" ]]; then
        selinux_config
    fi
	
	if [ "$DHPARAM" == true ]; then
		log "INFO" "Waiting for DHPARAM file to be created"; wait "$DH_PID"
		log "DEBUG" "Combine dhparam.pem cert into the certificate"
		cat $CERT_PATH/dhparam.pem >> $CERT_PATH/nextcloudcrt.pem
	fi
    
	service_status $FPM_PACKAGE
	service_status $APACHE
}

PREREQ_PACKAGES=(acl sudo wget curl unzip)

if [[ $ID_LIKE == "debian" ]] || [[ $ID == "debian" ]];  then
	PKG_MGR=apt-get
	PREREQ_PACKAGES+=(ca-certificates apt-transport-https gnupg2 libmagickcore*-extra)
    PHP_SOCK_PATH=/var/run/php/php$VERSION_NUMBER-fpm.sock
    BASE_PACKAGES=(mariadb-server php$VERSION_NUMBER php$VERSION_NUMBER-{ctype,curl,dom,fileinfo,fpm,gd,mbstring,memcached,posix,simplexml,xmlreader,xmlwriter,zip,mysql,bz2,intl,ldap,smbclient,bcmath,gmp,exif,imagick,cli})
    WEB_USER=www-data
    PHP_PATH=/etc/php/$VERSION_NUMBER/fpm
    FPM_PATH=/etc/php/$VERSION_NUMBER/fpm/pool.d
    FPM_PACKAGE=php$VERSION_NUMBER-fpm
elif [[ $ID_LIKE == "rhel centos fedora" ]]; then
	PKG_MGR=dnf
	PREREQ_PACKAGES+=(epel-release yum-utils bash-completion policycoreutils-python-utils selinux-policy-targeted ImageMagick mlocate bzip2)
    PHP_SOCK_PATH=/run/php-fpm/www.sock
    BASE_PACKAGES=(mariadb-server php php-{ctype,curl,dom,fileinfo,gd,json,libxml,mbstring,openssl,posix,session,simplexml,xmlreader,xmlwriter,zip,zlib,mysql,bz2,intl,ldap,smbclient,bcmath,gmp,exif,pecl-imagick,cli})
    PHP_PATH=/etc
    FPM_PATH=/etc/php-fpm.d
    FPM_PACKAGE=php-fpm
fi

while [ "$1" != "" ]; do
    case $1 in
    -a | --apache)
        if [[ $ID_LIKE == "debian" ]] || [[ $ID == "debian" ]];  then
            WEBSERVER=apache2
            WEBSERVER_LOG_DIR=/var/log/apache2
            APACHE_SITE_DIR=/etc/apache2/sites-available
        elif [[ $ID_LIKE == "rhel centos fedora" ]]; then
            WEBSERVER=httpd
            WEB_USER=apache
            WEBSERVER_LOG_DIR=/var/log/httpd
            APACHE_SITE_DIR=/etc/httpd/conf.d
			BASE_PACKAGES+=("mod_ssl")
        fi
        ;;
    -n | --nginx)
        WEBSERVER=nginx
        WEBSERVER_LOG_DIR=/var/log/nginx
        if [[ $ID_LIKE == "rhel centos fedora" ]]; then
            WEB_USER=nginx
        fi
        ;;

    -d | --dhparam-file)
        DHPARAM=true
		DHPARAM_SIZE=2048
        if [[ "$2" =~ ^[0-9]+$ ]]; then
            shift
            DHPARAM_SIZE=$1
        fi
        ;;

	-c | --caching)
		CACHING=true
		if [[ $ID_LIKE == "debian" ]] || [[ $ID == "debian" ]];  then
            BASE_PACKAGES+=("php$VERSION_NUMBER-apcu" "php$VERSION_NUMBER-redis" "redis")
        elif [[ $ID_LIKE == "rhel centos fedora" ]]; then
            BASE_PACKAGES+=("php-pecl-apcu" "php-pecl-redis6" "redis")
        fi
		;;

	-f | --fail2ban)
		FAIL2BAN=true
		BASE_PACKAGES+=("fail2ban")
		;;

	--firewall)
		SETUP_FIREWALL=true
		if [[ "${2,,}" == 'ufw' || "${2,,}" == 'firewalld' ]]; then
            shift
            FIREWALL=${1,,}
		elif [[ $ID_LIKE == *"$debian"* ]]; then
			FIREWALL=ufw
            echo "distro is Debian based"
		elif [[ $ID_LIKE == "rhel centos fedora" ]]; then
			FIREWALL=firewalld
		else
			log "ERROR" "Usage: --firewall [ ufw | firewalld ]"
			exit 1
        fi
		BASE_PACKAGES+=($FIREWALL)
		;;

    -h | --help)
        Help # run Help function
        exit 0
        ;;

    -s | --ssl-valid-days)
        shift
        if [[ "$1" =~ ^[0-9]+$ ]]; then
            SSL_DAYS=$1
        else
            log "Error" "Usage: -s | --ssl-valid-days [ 3650 ]"
            exit 1
        fi
        ;;
    
    *)
        log "ERROR" "Invalid selection"
        Help
        exit 1
        ;;
    esac
    shift # remove the current value for `$1` and use the next
done

################## Begining of Script ##################

log "INFO" "Starting script..."

[ "$(id -u)" -ne 0 ] && { log "ERROR" "INVALID USER: Must run as root"; Help; exit 1; }
[[ $ID_LIKE == "debian" ]] || [[ $ID == "debian" ]] || [[ $ID_LIKE == "rhel centos fedora" ]] || { log "ERROR" "INVALID: Distro unsupported"; log "ERROR" "Must be Debian or RedHat based distro"; Help; exit 1; }
[[ ! -v WEBSERVER ]] && { log "ERROR" "Please select a webserver to use."; Help; exit 1; }

log "DEBUG" "Options selected: Webserver = $WEBSERVER, DHPARAM setup = $DHPARAM, DHPARAM_SIZE = $DHPARAM_SIZE, FAIL2BAN setup = $FAIL2BAN, CACHING setup = $CACHING, SETUP_FIREWALL = $SETUP_FIREWALL, FIREWALL = $FIREWALL "

pkg_install "${PREREQ_PACKAGES[*]}"

base_php

# Generate Self Signed Certs, Uncomment to create a Diffie Helman
ssl_create

# Create a database with a user, grant privileges
mysql_setup

# Download, Extract and place nextcloud
nextcloud_install

${WEBSERVER}_setup

systemd_timer

# Autoconfig for Nextcloud
nc_unattended_install

# Optional upgrades
[ "$CACHING" = true ] && caching
[ "$FAIL2BAN" = true ] && fail2ban_setup
[ "$SETUP_FIREWALL" = true ] && firewall_config

echo "Enjoy your new Nextcloud server at: https://$SERVERNAME" >&3
echo "Username: $NC_USER" >&3
echo "Password: $NC_PASS" >&3

log "INFO" "Script complete"
