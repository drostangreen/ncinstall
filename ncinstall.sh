#!/usr/bin/env bash

. /etc/os-release

if [ -f /etc/timezone ]; then
    TIMEZONE=$(cat /etc/timezone)
elif [ -h /etc/localtime ]; then
    TIMEZONE=$(readlink /etc/localtime | sed "s@.*/zoneinfo/@@")
else
    hash=$(md5sum /etc/localtime | cut -d' ' -f1)
    TIMEZONE=$(find /usr/share/zoneinfo -type f ! -name 'posixrules' \
         -exec md5sum {} + | grep "^$hash" | head -n1 | sed 's@.*/zoneinfo/@@')
fi   

# PHP Version
VERSION="${VERSION:-8.5}"

# Webserver Vars
SERVERNAME="${SERVERNAME:-nextcloud.example.com}"
SSL_DAYS="${SSL_DAYS:-3650}"

# MariaDB/MySQL Vars
DB_NAME="${DB_NAME:-nextclouddb}"
DB_USER="${DB_USER:-dbadmin}"
DB_PASS="${DB_PASS:-password}"
DB_ROOT_PASS="${DB_ROOT_PASS:-password}"

# Nextcloud
NC_USER="${NC_USER:-ncadmin}"
NC_PASS="${NC_PASS:-password}"
LOG_DIR="${LOG_DIR:-/var/log/nextcloud}"

[ -f .env ] && source .env

set -e

Help(){
    echo "Setups up Nextcloud"
    echo
    echo "Default options: ssl validity days of 3650"
    echo "options:"
    echo "-a    sets apache as the web server"
    echo "-n    sets nginx as the web server"
    echo "-d    create Diffie-Hellman Parameter key *WARNING* this can take a long time"
    echo "-s    set the days for ssl validity"
    echo "-h    show help"
    echo
    echo '######################################################'
    echo "long options:"
    echo "--apache              sets apache2 as the web server"
    echo "--nginx               sets nginx as the web server"
    echo "--dhparam-file        create Diffie-Hellman Parameter key"
    echo "--ssl-valid-days      set the days for ssl validity"
    echo "--help                show help"
}

Error(){
    echo "Error at line $1"
}
trap 'Error $LINENO' ERR

pause(){
    read -p "$*"
}

cron_setup(){
    crontabs_dir=/var/spool/cron/crontabs

    echo "*/5 * * * * php --define apc.enable_cli=1 -f $ROOT_DIR/cron.php" > $CRONTABS_DIR/$WEB_USER

    chown $WEB_USER:crontab $CRONTABS_DIR/$WEB_USER
    chmod 600 $CRONTABS_DIR/$WEB_USER
}

deb_repo(){
    echo "Adding Sury repo"; echo "deb https://packages.sury.org/php/ $VERSION_CODENAME main" |  tee /etc/apt/sources.list.d/sury-php.list > /dev/null 2>&1
    echo "Adding GPG key for Sury repo"; curl -fsSL  https://packages.sury.org/php/apt.gpg|  gpg --dearmor -o /etc/apt/trusted.gpg.d/sury-keyring.gpg > /dev/null 2>&1
    echo "Updating repos"; apt update > /dev/null 2>&1
}

focal_repo(){
    echo "adding ondrej/php repo"; add-apt-repository -y ppa:ondrej/php > /dev/null 2>&1
    echo "Updating repos"; apt update > /dev/null 2>&1
}

redhat_repo(){
    echo "Add Remis repo for PHP"; dnf install -y https://rpms.remirepo.net/enterprise/remi-release-${VERSION_ID%%.*}.rpm > /dev/null 2>&1
}

fedora_repo(){
    echo "Add Remis repo for PHP"; dnf -y install http://rpms.remirepo.net/fedora/remi-release-$VERSION_ID.rpm > /dev/null 2>&1
}

base_php(){
    $ADD_REPO
    if [[ $ID_LIKE == "debian" ]] || [[ $ID == "debian" ]]; then
        echo "Installing Base"; apt install -y $WEBSERVER ${BASE_PACKAGES[*]} > /dev/null 2>&1
        apt install -y php$VERSION > /dev/null 2>&1
    elif [[ $ID_LIKE == "rhel centos fedora" ]]; then
        echo "Setting PHP to version $VERSION"; dnf module enable php:remi-$VERSION -y > /dev/null 2>&1
        echo "Installing Base"; dnf install -y $WEBSERVER ${BASE_PACKAGES[*]} > /dev/null 2>&1
    fi
    echo "Enabling Services"
    systemctl enable --now $WEBSERVER mariadb > /dev/null 2>&1
}

php_config(){
    # configure php ini file, set normal params then setup for memcache

    echo "Backup php.ini file then modify"; sed -i.bak "s|^memory_limit = .*|memory_limit = 512M|;s|^upload_max_filesize = .*|upload_max_filesize = 500M|;s|^post_max_size = .*|post_max_size = 500M|;s|^max_execution_time = .*|max_execution_time = 300|;s|\;date.timezone =|date.timezone = $TIMEZONE|" $PHP_PATH/php.ini
    sed -i "s/^;opcache\.enable=.*/opcache\.enable=1/;s/^;opcache\.interned_strings_buffer=.*/opcache\.interned_strings_buffer=20/;s/^;opcache\.max_accelerated_files=.*/opcache\.max_accelerated_files=10000/;s/^;opcache\.memory_consumption=.*/opcache.memory_consumption=128/;s/^;opcache\.save_comments=.*/opcache.save_comments=1/;s/^;opcache\.revalidate_freq=.*/opcache.revalidate_freq=1/;s|^;open_basedir.*|open_basedir = $ROOT_DIR:$LOG_DIR:/dev/urandom:/tmp|" $PHP_PATH/php.ini
}

nextcloud_install(){
    echo "Installing Nextcloud"; wget -q https://download.nextcloud.com/server/releases/latest.zip
    echo "Unzipping"; unzip latest.zip > /dev/null 2>&1 && rm latest.zip
    mv nextcloud $ROOT_DIR
    mkdir $ROOT_DIR/data
    chown -R $WEB_USER:$WEB_USER $ROOT_DIR
    chmod -R 755 $ROOT_DIR
}

ssl_create(){
    # Generate Self Signed Certs, Uncomment to create a Diffie Helman
    openssl req -newkey rsa:4096 -x509 -sha256 -days $SSL_DAYS -nodes -out $CERT_PATH/nextcloudcrt.pem -keyout $KEY_PATH/nextcloud.key -subj "/C=US/ST=/L=/O=/OU=/CN=$SERVERNAME" > /dev/null 2>&1
    if [[ $DHPARAM == true ]]; then
        openssl dhparam -out $CERT_PATH/dhparam.pem 4096 > /dev/null 2>&1
    else
        true
    fi
}

fail2ban_setup(){
    if [[ $ID_LIKE == "debian" ]] || [[ $ID == "debian" ]]; then
        echo "Installing Fail2ban"; apt install -y fail2ban > /dev/null 2>&1
    elif [[ $ID_LIKE == "rhel centos fedora" ]]; then
        echo "Installing Fail2ban"; dnf install -y fail2ban > /dev/null 2>&1

    fi

    # Create Filter
	cat <<- EOF > /etc/fail2ban/filter.d/nextcloud.conf
	[Definition]
	groupsre = (?:(?:,?\s*"\w+":(?:"[^"]+"|\w+))*)
	failregex = ^\{%(_groupsre)s,?\s*"remoteAddr":"<HOST>"%(_groupsre)s,?\s*"message":"Login failed:
                ^\{%(_groupsre)s,?\s*"remoteAddr":"<HOST>"%(_groupsre)s,?\s*"message":"Trusted domain error.
	datepattern = ,?\s*"time"\s*:\s*"%%Y-%%m-%%d[T ]%%H:%%M:%%S(%%z)?"
	EOF

	# Create Jail
	cat <<- EOF > /etc/fail2ban/jail.d/nextcloud.local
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
    echo "Setup logging"; sed -i.bak  "$ i\ \ 'logfile' => '$LOG_DIR/nextcloud.log',\n\ \ 'loglevel' => 2," $ROOT_DIR/config/config.php

	if [ -d $LOG_DIR ]; then
		echo "$LOG_DIR already exists"
	else
		echo "Create $LOG_DIR"
		mkdir $LOG_DIR > /dev/null 2>&1
		chown www-data:www-data $LOG_DIR > /dev/null 2>&1
	fi

    if [[ $ID == "debian" ]]; then
        echo "sshd_backend = systemd" >> /etc/fail2ban/paths-debian.conf > /dev/null 2>&1
    fi

    systemctl enable --now fail2ban > /dev/null 2>&1
    echo "Fail2ban installed and configured"
}

optional_optimization(){
    sed -i.bak  "$ i\ \ 'default_phone_region' => 'US',\n\ \ 'maintenance_window_start' => ""6"",\n\ \ 'memcache.local' => ""'\\\\OC\\\\Memcache\\\\APCu'"",\n\ \ 'memcache.distributed' => ""'\\\\OC\\\\Memcache\\\\Redis'"",\n\ \ 'memcache.locking' => ""'\\\\OC\\\\Memcache\\\\Redis'""," $ROOT_DIR/config/config.php
    sed -i.bak  "$ i\ \ 'redis' => [\n\t 'host' => ""'localhost'"",\n\t 'port' => ""6379"",\n]""," $ROOT_DIR/config/config.php
    sed -i 's/\\/\\\\/g' $ROOT_DIR/config/config.php

    systemctl enable --now redis-server > /dev/null 2>&1

    echo "Enjoy your new Nextcloud at https://$SERVERNAME!"
}

mysql_setup(){
	mysql -sfu root <<-EOF
	-- set root password
	UPDATE mysql.user SET Password=PASSWORD('$DB_ROOT_PASS') WHERE User='root';
	-- delete anonymous users
	DELETE FROM mysql.user WHERE User='';
	-- delete remote root capabilities
	DELETE FROM mysql.user WHERE User='root' AND Host NOT IN ('localhost', '127.0.0.1', '::1');
	-- drop database 'test'
	DROP DATABASE IF EXISTS test;
	-- also make sure there are lingering permissions to it
	DELETE FROM mysql.db WHERE Db='test' OR Db='test\\_%';
	-- make changes immediately
	FLUSH PRIVILEGES;
	EOF


	# Create a database with a user, grant privileges
	mysql --user=root --password=password <<-EOF
	CREATE DATABASE ${DB_NAME};
	CREATE USER '${DB_USER}'@'localhost' IDENTIFIED BY '${DB_PASS}';
	GRANT ALL ON ${DB_NAME}.* TO '${DB_USER}'@'localhost';
	FLUSH PRIVILEGES;
	EOF
}

nc_autoconfig(){
	cat <<- EOF > $ROOT_DIR/config/autoconfig.php
	<?php
	\$AUTOCONFIG = array(
	"dbtype"        => "mysql",
	"dbname"        => "$DB_NAME",
	"dbuser"        => "$DB_USER",
	"dbpass"        => "$DB_PASS",
	"dbhost"        => "localhost",
	"dbtableprefix" => "",
	"adminlogin"    => "$NC_USER",
	"adminpass"     => "$NC_PASS",
	"directory"     => "$ROOT_DIR/data",
	);
	EOF
}

selinux_config(){
    semanage fcontext -a -t httpd_sys_rw_content_t "$ROOT_DIR/config(/.*)?"
    semanage fcontext -a -t httpd_sys_rw_content_t "$ROOT_DIR/apps(/.*)?"
    semanage fcontext -a -t httpd_sys_rw_content_t "$ROOT_DIR/.htaccess"
    semanage fcontext -a -t httpd_sys_rw_content_t "$ROOT_DIR/.user.ini"
    semanage fcontext -a -t httpd_sys_rw_content_t "$ROOT_DIR/3rdparty/aws/aws-sdk-php/src/data/logs(/.*)?"

    restorecon -R "$ROOT_DIR"

    setsebool -P httpd_can_network_connect on
    setsebool -P httpd_execmem 1
}

nginx_setup(){

	sed -i.bak 's/\bjs\b/& mjs/' /etc/nginx/mime.types

	cat <<- EOF > /etc/nginx/conf.d/nextcloud.conf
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
	    #ssl_dhparam $CERT_PATH/dhparam.pem ;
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
	        fastcgi_max_temp_file_size 0
	    location ~ \.(?:css|js|mjs|svg|gif|png|jpg|ico|wasm|tflite|map)$ {
	        try_files \$uri /index.php\$request_uri;
	        add_header Cache-Control "public, max-age=15778463, \$asset_immutable";
	        access_log off;     # Optional: Don't log access to assets
	        location ~ \.wasm$ {
	            default_type application/wasm;
	
	    location ~ \.woff2?$ {
	        try_files \$uri /index.php\$request_uri;
	        expires 7d;
	        access_log off        
	    location /remote {
	        return 301 /remote.php\$request_uri        
	    location / {
	        try_files \$uri \$uri/ /index.php\$request_uri;
	    }
	}
	EOF

	if [ -f $CERT_PATH/dhparam.pem ];
	then
		sed -i '/ssl_dhparam.*/s/#//g' /etc/nginx/conf.d/nextcloud.conf
	fi 

	php_config
	sed -i.bak '/env\[/s/^;//g' $fpm_path/www.conf
	sed -i 's/pm\.max_children =.*/pm\.max_children = 120/;s/pm\.start_servers =.*/pm\.start_servers = 12/;s/pm\.min_spare_servers =.*/pm\.min_spare_servers = 6/;s/pm\.max_spare_servers =.*/pm\.max_spare_servers = 18/' $fpm_path/www.conf

	if [[ $ID_LIKE == "rhel centos fedora" ]]; then
		sed -i "s/user =.*/user = $WEB_USER/;s/group =.*/group = $WEB_USER/" $fpm_path/www.conf
		
		chgrp -R nginx /var/lib/php/{opcache,session,wsdlcache}
		semanage fcontext -a -t httpd_sys_rw_content_t "$ROOT_DIR/data(/.*)?"
		selinux_config
		chcon -t httpd_sys_rw_content_t $ROOT_DIR -R
		setfacl -R -m u:nginx:rwx /var/lib/php/opcache/
		setfacl -R -m u:nginx:rwx /var/lib/php/session/
		setfacl -R -m u:nginx:rwx /var/lib/php/wsdlcache
	fi

	#enable nginx virtual host
	systemctl enable --now $fpm_package > /dev/null 2>&1
	systemctl restart nginx $fpm_package > /dev/null 2>&1
}

apache_setup(){
    if [[ $ID_LIKE == "rhel centos fedora" ]]; then
        dnf install -y mod_ssl > /dev/null 2>&1
    fi

    cat <<- EOF > $APACHE_site_dir/nextcloud.conf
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

	    ErrorLog ${webserver_log_dir}/error.log
	    CustomLog ${webserver_log_dir}/access.log combined
	</VirtualHost>
	EOF

    php_config
    sed -i.bak '/env\[/s/^;//g' $fpm_path/www.conf
    sed -i 's/pm\.max_children =.*/pm\.max_children = 120/;s/pm\.start_servers =.*/pm\.start_servers = 12/;s/pm\.min_spare_servers =.*/pm\.min_spare_servers = 6/;s/pm\.max_spare_servers =.*/pm\.max_spare_servers = 18/' $fpm_path/www.conf


    if [[ $ID_LIKE == "debian" ]] || [[ $ID == "debian" ]]; then
        #enable apache virtual host if debian based
        echo "Disable default site"; a2dissite 000-default.conf > /dev/null 2>&1
        echo "Enable nextcloud.conf"; a2ensite nextcloud.conf > /dev/null 2>&1
        a2enmod rewrite headers env dir mime ssl mpm_event proxy_fcgi setenvif > /dev/null 2>&1
        a2enconf php$VERSION-fpm > /dev/null 2>&1
        phpenmod bcmath gmp imagick intl > /dev/null 2>&1
    elif [[ $ID_LIKE == "rhel centos fedora" ]]; then
        selinux_config
    fi

    systemctl enable --now $fpm_package > /dev/null 2>&1
    systemctl restart $APACHE $fpm_package > /dev/null 2>&1
}

if [[ $ID_LIKE == "debian" ]] || [[ $ID == "debian" ]];  then
    APACHE=apache2
    PHP_SOCK_PATH=/var/run/php/php$VERSION-fpm.sock
    BASE_PACKAGES=(mariadb-server cron redis redis-server wget unzip libmagickcore-6.q16-6-extra php$VERSION-{ctype,curl,dom,fileinfo,fpm,gd,mbstring,memcached,posix,redis,simplexml,xmlreader,xmlwriter,zip,mysql,bz2,intl,ldap,smbclient,bcmath,gmp,exif,apcu,imagick,cli})
    APACHE_SITE_DIR=/etc/apache2/sites-available
    WEB_USER=www-data
    PHP_PATH=/etc/php/$VERSION/fpm
    FPM_PATH=/etc/php/$VERSION/fpm/pool.d
    FPM_PACKAGE=php$VERSION-fpm
    KEY_PATH=/etc/ssl/private
    CERT_PATH=/etc/ssl/certs
    if [[ $ID == debian ]]; then
        ADD_REPO=deb_repo
    elif [[ $ID == ubuntu ]] && [[ "${VERSION_ID%%.*}" -lt 22 ]]; then
        ADD_REPO=focal_repo
    elif [[ $ID == ubuntu ]] && [[ "${VERSION_ID%%.*}" -ge 22 ]]; then
        true
    fi
elif [[ $ID_LIKE == "rhel centos fedora" ]]; then
    APACHE=httpd
    PHP_SOCK_PATH=/run/php-fpm/www.sock
    BASE_PACKAGES=(mariadb-server redis cron wget unzip php php-{ctype,curl,dom,fileinfo,gd,json,libxml,mbstring,openssl,posix,session,simplexml,xmlreader,xmlwriter,zip,zlib,mysql,bz2,intl,ldap,smbclient,bcmath,gmp,exif,apcu,imagick,cli})
    APACHE_SITE_DIR=/etc/httpd/conf.d
    PHP_PATH=/etc
    FPM_PATH=/etc/php-fpm.d
    FPM_PACKAGE=php-fpm
    KEY_PATH=/etc/pki/tls/private
    CERT_PATH=/etc/pki/tls/certs
    if [[ $ID_LIKE == "rhel centos fedora" ]] && [[ $ID != "fedora" ]]; then
        ADD_REPO=redhat_repo
    elif [[ $ID == "fedora" ]]; then   
        ADD_REPO=fedora_repo
    fi
fi

if [[ $# -eq 0 ]]; then
    Help
    exit 1
fi

while [ "$1" != "" ]; do
    case $1 in
    -a | --apache)
        WEBSERVER=$APACHE
        WEBSERVER_SETUP=apache_setup
        ROOT_DIR=/var/www/html/nextcloud
        if [[ $ID_LIKE == "rhel centos fedora" ]]; then
            WEB_USER=apache
            WEBSERVER_LOG_DIR=/var/log/httpd
        elif [[ $ID_LIKE == "debian" ]] || [[ $ID == "debian" ]];  then
            WEBSERVER_LOG_DIR=/var/log/apache2
        fi
        ;;
    -n | --nginx)
        WEBSERVER=nginx
        WEBSERVER_SETUP=nginx_setup
        WEBSERVER_LOG_DIR=/var/log/nginx
        if [[ $ID_LIKE == "rhel centos fedora" ]]; then
            WEB_USER=nginx
            ROOT_DIR=/usr/share/nginx/html/nextcloud
        elif [[ $ID_LIKE == "debian" ]] || [[ $ID == "debian" ]]; then
            ROOT_DIR=/var/www/html/nextcloud
        fi
        ;;

    -d | --dhparam-file)
        DHPARAM=true
        ;;

    -h | --help)
        Help # run Help function
        exit 0
        ;;

    -s | --ssl-valid-days)
        shift
        SSL_DAYS=$1
        ;;
    
    * | -na | -an)
        echo Invalid option
        Help
        exit 1
        ;;
    esac
    shift # remove the current value for `$1` and use the next
done

################## Begining of Script ##################

if [ "$EUID" -ne 0 ]
  then echo "Please run as root"; Help
  exit 1
fi

if [[ $ID_LIKE == "debian" ]] || [[ $ID == "debian" ]]; then
    echo "Updating repos"; apt update > /dev/null 2>&1
    echo "Installing Prereqs for PHP"; apt install -y ca-certificates apt-transport-https software-properties-common gnupg2 > /dev/null 2>&1
elif [[ $ID_LIKE == "rhel centos fedora" ]]; then
    echo "Installing Prereqs for PHP"; dnf install -y  acl yum-utils unzip curl wget bash-completion policycoreutils-python-utils mlocate bzip2 > /dev/null 2>&1
else
    echo "Unsupported Distro"
    echo "Must be Debian or RedHat based distro"
    exit 1
fi

base_php

# Create a database with a user, grant privileges
mysql_setup

# Download, Extract and place nextcloud
nextcloud_install

# Generate Self Signed Certs, Uncomment to create a Diffie Helman
ssl_create

$WEBSERVER_setup

cron_setup

# Autoconfig for Nextcloud
nc_autoconfig

echo "Finish installing nexctloud at https://$SERVERNAME"
echo "You will either select to install recommended apps or skip for most minimal setup"
echo "First login is automatic"
echo "Username: $NC_USER"
echo "Password: $NC_PASS"
pause "Press [ENTER] to continue..."

# Default Yes to question

read -p "Setup Memcache/Redis and fix Default Phone Region Error (Y/n)"
if [[ $REPLY =~ ^[Nn]$ ]]; then
    echo "No to caching selected"
else
    optional_optimization
fi

read -p "Setup fail2ban (Y/n)"
if [[ $REPLY =~ ^[Nn]$ ]]; then
    echo "Enjoy your new Nextcloud at https://$SERVERNAME!"
    exit
else
    fail2ban_setup
    echo "Enjoy your new Nextcloud at https://$SERVERNAME!"
fi
