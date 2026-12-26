#!/bin/bash
release_url=""
release_version=""
case $# in
    0) ;;
    1)
        if [[ "$1" == --help || "$1" == -h ]]; then
            echo "Usage: bash install.sh [VERSION | --url HTTP_URL]"
            exit 0
        fi
        [[ "$1" != -* ]] || { echo "Usage: bash install.sh [VERSION | --url HTTP_URL]" >&2; exit 2; }
        release_version=$1
        ;;
    2)
        [[ "$1" == --url && "$2" =~ ^https?://[^[:space:]]+$ ]] || {
            echo "Usage: bash install.sh [VERSION | --url HTTP_URL]" >&2
            exit 2
        }
        release_url=$2
        ;;
    *) echo "Usage: bash install.sh [VERSION | --url HTTP_URL]" >&2; exit 2 ;;
esac

update_install_info() {
    local newtext="$1"
    touch "/tmp/last_text.txt"
    if [ -f "/tmp/last_text.txt" ]; then
        lasttext=$(cat /tmp/last_text.txt)
    else
        lasttext=""
    fi
    clear
    if [ -n "$lasttext" ]; then
        echo -e "$lasttext"
        echo "----------------"
    fi
    echo "$newtext" >> /tmp/last_text.txt
    tmpfile=$(mktemp)
    awk '!seen[$0]++' /tmp/last_text.txt > "$tmpfile" && mv "$tmpfile" /tmp/last_text.txt
}
red='\033[0;31m'
green='\033[0;32m'
blue='\033[0;34m'
yellow='\033[0;33m'
plain='\033[0m'
###############################################
echo "#shahanDNS
nameserver 8.8.8.8" > /etc/resolv.conf
rm -fr "/tmp/last_text.txt"
update_install_info "Load Startup Items"
update_install_info "ShaHaN Panel Installation :) By HamedAp"
update_install_info "Please Wait . . ."
printshahan() {
    text="$1"
    delay="$2"
    for ((i=0; i<${#text}; i++)); do
        echo -n "${text:$i:1}"
        sleep $delay
    done
    echo
}
function isRoot() {
	if [ "$EUID" -ne 0 ]; then
		return 1
	fi
}
if ! isRoot; then
	echo "Sorry, you need to run this as root"
	exit 1
fi
export PATH=$PATH:/usr/local/bin
panelporttmp=$(sudo lsof -i -P -n | grep -i LISTEN | grep apache2 | awk '{if(!seen[$9]++)print $9;exit}')
panelportt=$(echo $panelporttmp | sed 's/[^0-9]*//g' )
sed -i 's/#Port 22/Port 22/' /etc/ssh/sshd_config
po=$(cat /etc/ssh/sshd_config | grep "^Port")
port=$(echo "$po" | sed "s/Port //g")
adminuser=$(mysql -r -N -e "use ShaHaN; select adminuser from setting where id='1';")
adminpass=$(mysql -r -N -e "use ShaHaN; select adminpassword from setting where id='1';")
panel_folder=$(mysql -N -e "SELECT panel_folder FROM ShaHaN.setting WHERE id=1" 2>/dev/null | head -n 1)
if [[ ! "$panel_folder" =~ ^[A-Za-z0-9][A-Za-z0-9_-]{1,39}$ ]] ||
   [[ ! -d "/var/www/html/$panel_folder" ]] || [[ -L "/var/www/html/$panel_folder" ]]; then
    panel_folder=p
fi

# The database account in config.php is separate from the panel login stored in
# ShaHaN.setting: changing the panel password never changes the database one.
panel_config=/var/www/html/p/config.php

# Prints the value of a quoted string variable in config.php without running it.
# Exit code 3 means that the variable is missing, empty or a release placeholder.
panel_config_get() {
    php -n -r '
        $source = file_get_contents($argv[1]);
        if (!is_string($source)) exit(1);
        $pattern = "/^[ \t]*\\$" . $argv[2] . "\s*=\s*(\x27(?:[^\x27\\\\]|\\\\.)*\x27|\"(?:[^\"\\\\]|\\\\.)*\")\s*;/ms";
        if (!preg_match_all($pattern, $source, $matches)) exit(3);
        $literal = end($matches[1]);
        $body = substr($literal, 1, -1);
        $value = $literal[0] === "\x27" ? preg_replace("/\\\\([\\\\\x27])/", "\$1", $body) : stripcslashes($body);
        if (in_array($value, ["", "adminuser", "adminpass"], true)) exit(3);
        echo $value;
    ' "$panel_config" "$1"
}

# Usage: panel_config_set NAME VALUE. The value is passed on stdin, so it does
# not show in the process list and needs no escaping.
panel_config_set() {
    printf '%s' "$2" | php -n -r '
        $value = stream_get_contents(STDIN);
        $source = file_get_contents($argv[1]);
        if (!is_string($source)) exit(1);
        $pattern = "/^([ \t]*\\$" . $argv[2] . "\s*=\s*)(\x27(?:[^\x27\\\\]|\\\\.)*\x27|\"(?:[^\"\\\\]|\\\\.)*\")\s*;/ms";
        $source = preg_replace_callback($pattern, fn($m) => $m[1] . var_export($value, true) . ";", $source, -1, $count);
        if (!is_string($source) || $count < 1) exit(1);
        exit(file_put_contents($argv[1], $source, LOCK_EX) === strlen($source) ? 0 : 1);
    ' "$panel_config" "$1"
}

sql_quote() {
    printf "'%s'" "$(printf '%s' "$1" | sed -e 's/\\/\\\\/g' -e "s/'/''/g")"
}

# HOME is changed so that a password in /root/.my.cnf cannot replace this one.
panel_db_login_works() {
    HOME=/nonexistent MYSQL_PWD="$2" mysql --user="$1" --host=localhost ShaHaN -e 'SELECT 1' >/dev/null 2>&1
}

# Makes the database accept the account from config.php. A working account is
# never dropped and its password is never changed.
ensure_panel_db_user() {
    local account password
    if ! panel_db_login_works "$1" "$2"; then
        case "$1" in
            root|mysql|mariadb.sys)
                echo "config.php uses the system database account '$1' and its password is not accepted." >&2
                return 1 ;;
        esac
        account="$(sql_quote "$1")@'localhost'"
        password=$(sql_quote "$2")
        mysql <<< "CREATE USER IF NOT EXISTS $account IDENTIFIED BY $password;
ALTER USER $account IDENTIFIED BY $password;
GRANT ALL ON *.* TO $account;
FLUSH PRIVILEGES;" || return 1
        panel_db_login_works "$1" "$2"
    fi
}

deploy_panel_archive() {
    local archive=$1 stage item target old_config old_root old_panel_rules stale
    stage=$(mktemp -d /var/www/shahan-update.XXXXXX) || return 1
    if ! unzip -oq "$archive" -d "$stage" || [[ ! -d "$stage/p" ]]; then
        echo "Panel release is missing its p directory or could not be extracted." >&2
        return 1
    fi
    target="/var/www/html/$panel_folder"
    old_config=$(mktemp /var/www/shahan-config.XXXXXX) || return 1
    old_root=$(mktemp /var/www/shahan-root-rules.XXXXXX) || return 1
    if [[ -f "$target/config.php" ]]; then cp -a "$target/config.php" "$old_config" || return 1; fi
    if [[ "$panel_folder" != p && -f /var/www/html/.htaccess ]]; then
        cp -a /var/www/html/.htaccess "$old_root" || return 1
    fi
    for item in "$stage"/* "$stage"/.[!.]* "$stage"/..?*; do
        [[ -e "$item" ]] || continue
        [[ "${item##*/}" == p ]] && continue
        [[ "$panel_folder" != p && "${item##*/}" == .htaccess ]] && continue
        cp -a "$item" /var/www/html/ || return 1
    done
    mkdir -p "$target" || return 1
    cp -a "$stage/p/." "$target/" || return 1
    if [[ -s "$old_config" ]]; then cp -a "$old_config" "$target/config.php" || return 1; fi
    if [[ "$panel_folder" != p ]]; then
        [[ -s "$old_root" ]] && cp -a "$old_root" /var/www/html/.htaccess
        PANEL_FOLDER_NAME="$panel_folder" php -r '
            $name = getenv("PANEL_FOLDER_NAME");
            require "/var/www/html/" . $name . "/panel-folder.php";
            $path = "/var/www/html/" . $name . "/.htaccess";
            $rules = panelFolderSiteRules(file_get_contents($path), $name);
            if (!is_string($rules) || file_put_contents($path, $rules) !== strlen($rules)) exit(1);
            $root = "/var/www/html/.htaccess";
            $rootRules = panelFolderRootRules(file_get_contents($root), "p", $name);
            if (!is_string($rootRules) || file_put_contents($root, $rootRules) !== strlen($rootRules)) exit(1);
        ' || return 1
        if [[ -L /var/www/html/p ]]; then
            [[ "$(readlink /var/www/html/p)" == "$panel_folder" ]] || return 1
        elif [[ -e /var/www/html/p ]]; then
            stale="/var/backups/shahan-panel-p-$(date +%Y%m%d%H%M%S)"
            mkdir -p /var/backups
            mv /var/www/html/p "$stale" || return 1
        fi
        [[ -L /var/www/html/p ]] || ln -s "$panel_folder" /var/www/html/p || return 1
    fi
    rm -rf "$stage"
    rm -f "$old_config" "$old_root"
}
sudo wget -q -4 -O /usr/local/bin/shahan https://raw.githubusercontent.com/HamedAp/Ssh-User-management/main/screenshot/shahan &
wait
sudo chmod a+rx /usr/local/bin/shahan
clear
sudo wget -q -4 -O /usr/local/bin/shahancheck https://raw.githubusercontent.com/HamedAp/Ssh-User-management/main/screenshot/shahancheck &
wait
sudo chmod a+rx /usr/local/bin/shahancheck
clear
sudo wget -q -4 -O /root/wg.sh.x https://shahanpanel.com/wg.sh.x &
wait
sudo chmod a+rx /root/wg.sh.x
clear
sudo wget -q -4 -O /root/shadow.sh.x https://github.com/HamedAp/Ssh-User-management/raw/main/shadow.sh.x &
wait
sudo chmod a+rx /root/shadow.sh.x
clear
sudo wget -q -4 -O /root/signbox.sh.x https://github.com/HamedAp/Ssh-User-management/raw/main/signbox.sh.x &
wait
sudo chmod a+rx /root/signbox.sh.x
clear
sudo wget -q -4 -O /root/updatesignbox.sh.x https://github.com/HamedAp/Ssh-User-management/raw/main/updatesignbox.sh.x &
wait
sudo chmod a+rx /root/updatesignbox.sh.x
clear
sudo sed -i 's/^session.gc_maxlifetime = .*/session.gc_maxlifetime = 86400/' /etc/php/8.1/apache2/php.ini
clear
echo ""
printshahan "ShaHaN Panel Installation :) By HamedAp" 0.1
echo ""
echo ""
printshahan "Please Wait . . ." 0.1
echo ""
echo ""
admin_prompted=0
if [ -n "$adminuser"  ]; then
adminusername=$adminuser
adminpassword=$adminpass
else
admin_prompted=1
adminusername=admin
echo -e "\nPlease input Panel admin user."
printf "Default user name is \e[33m${adminusername}\e[0m, let it blank to use this user name: "
read usernametmp
case "$usernametmp" in
    root|mysql|mariadb.sys)
        echo "'$usernametmp' is a system database account. Run the installer again and choose another user name." >&2
        exit 1 ;;
esac
if [[ -n "${usernametmp}" ]]; then
    adminusername=${usernametmp}
fi
adminpassword=123456
echo -e "\nPlease input Panel admin password."
printf "Default password is \e[33m${adminpassword}\e[0m, let it blank to use this password : "
read passwordtmp
if [[ -n "${passwordtmp}" ]]; then
    adminpassword=${passwordtmp}
fi
fi
file=/etc/systemd/system/videocall.service
if [ -e "$file" ]; then
    echo ""
else
udpport=7300
fi
ipv4=$(curl -s ipv4.icanhazip.com)
sudo sed -i '/www-data/d' /etc/sudoers &
wait
sudo sed -i '/apache/d' /etc/sudoers & 
wait
sed -i 's@#Banner none@Banner /var/www/html/p/banner.txt@' /etc/ssh/sshd_config
sed -i 's@#PrintMotd yes@PrintMotd yes@' /etc/ssh/sshd_config
sed -i 's@#PrintMotd no@PrintMotd yes@' /etc/ssh/sshd_config
if command -v apt-get >/dev/null; then
update_install_info "${green}Update And Upgrade Finished $plain"
apt update -y
rm -fr /etc/php/7.4/apache2/conf.d/00-ioncube.ini
sudo apt -y install software-properties-common
sudo apt install ca-certificates apt-transport-https qrencode -y
apt install shc gcc -y
echo iptables-persistent iptables-persistent/autosave_v4 boolean true | sudo debconf-set-selections
echo iptables-persistent iptables-persistent/autosave_v6 boolean true | sudo debconf-set-selections
sudo add-apt-repository ppa:ondrej/php -y
apt install apache2 zip unzip net-tools curl mariadb-server iptables-persistent vnstat nftables -y
apt install jq cpulimit -y
update_install_info "${green}Apache And Database Installed $plain"
apt  install php8.1-sqlite3 -y
string=$(php -v)
if [[ $string == *"8.1"* ]]; then
apt autoremove -y
  echo "PHP Is Installed :)"
else
apt remove php7* -y &
wait
apt remove php* -y
apt remove php -y
apt autoremove -y
apt install php8.1 php8.1-mysql php8.1-xml php8.1-curl php8.1-zip cron -y
fi
# Also needed when PHP 8.1 was already there: the panel and its backup helper
# do not work without these extensions.
sudo apt install php8.1-mbstring php8.1-mysql php8.1-xml php8.1-curl php8.1-zip -y
update_install_info "${green}PHP8.1 Installed $plain"
if [[ -n "$release_url" ]]; then
    link=$release_url
elif [[ -n "$release_version" ]]; then
    lastzip=${release_version//./}
    link="https://github.com/HamedAp/Ssh-User-management/releases/download/$release_version/$lastzip.zip"
else
    link=$(sudo curl -fsSL "https://api.github.com/repos/HamedAp/Ssh-User-management/releases/latest" | grep '"browser_download_url":' | sed -E 's/.*"([^"]+)".*/\1/' | head -n 1)
fi
if [[ -z "$link" ]] || ! sudo wget -O /var/www/html/update.zip -- "$link"; then
    echo "Could not download the panel ZIP: $link" >&2
    exit 1
fi
update_install_info "${green}Panel Source Downloaded $plain"
deploy_panel_archive /var/www/html/update.zip || exit 1
update_install_info "${green}Unzip Finished $plain"

echo 'www-data ALL=(ALL:ALL) NOPASSWD:/bin/systemctl restart s-box.service
www-data ALL=(ALL:ALL) NOPASSWD:/usr/bin/php-cgi
www-data ALL=(ALL:ALL) NOPASSWD:/etc/init.d/shadowsocks
www-data ALL=(ALL:ALL) NOPASSWD:/usr/sbin/sshd
www-data ALL=(ALL:ALL) NOPASSWD:/usr/sbin/adduser
www-data ALL=(ALL:ALL) NOPASSWD:/usr/sbin/useradd
www-data ALL=(ALL:ALL) NOPASSWD:/usr/sbin/userdel
www-data ALL=(ALL:ALL) NOPASSWD:/usr/bin/sed
www-data ALL=(ALL:ALL) NOPASSWD:/usr/bin/cat
www-data ALL=(ALL:ALL) NOPASSWD:/usr/bin/passwd
www-data ALL=(ALL:ALL) NOPASSWD:/usr/bin/curl
www-data ALL=(ALL:ALL) NOPASSWD:/usr/bin/kill
www-data ALL=(ALL:ALL) NOPASSWD:/usr/bin/killall
www-data ALL=(ALL:ALL) NOPASSWD:/usr/bin/pkill
www-data ALL=(ALL:ALL) NOPASSWD:/usr/bin/lsof
www-data ALL=(ALL:ALL) NOPASSWD:/usr/sbin/lsof
www-data ALL=(ALL:ALL) NOPASSWD:/usr/bin/sed
www-data ALL=(ALL:ALL) NOPASSWD:/usr/bin/rm
www-data ALL=(ALL:ALL) NOPASSWD:/usr/bin/crontab
www-data ALL=(ALL:ALL) NOPASSWD:/usr/bin/mysqldump
www-data ALL=(ALL:ALL) NOPASSWD:/usr/bin/pgrep
www-data ALL=(ALL:ALL) NOPASSWD:/usr/bin/netstat
www-data ALL=(ALL:ALL) NOPASSWD:/bin/systemctl restart sshd
www-data ALL=(ALL:ALL) NOPASSWD:/bin/systemctl restart videocall
www-data ALL=(ALL:ALL) NOPASSWD:/bin/systemctl restart dropbear
www-data ALL=(ALL:ALL) NOPASSWD:/bin/systemctl daemon-reload
www-data ALL=(ALL:ALL) NOPASSWD:/bin/systemctl restart syslog
www-data ALL=(ALL:ALL) NOPASSWD:/usr/local/bin/ocpasswd
www-data ALL=(ALL:ALL) NOPASSWD:/usr/local/bin/occtl
www-data ALL=(ALL:ALL) NOPASSWD:/usr/sbin/iptables
www-data ALL=(ALL:ALL) NOPASSWD:/usr/sbin/nft
www-data ALL=(ALL:ALL) NOPASSWD:/usr/sbin/iptables-save
www-data ALL=(ALL:ALL) NOPASSWD:/bin/systemctl restart tuic
www-data ALL=(ALL:ALL) NOPASSWD:/usr/bin/uuidgen
www-data ALL=(ALL:ALL) NOPASSWD:/usr/bin/who
www-data ALL=(ALL:ALL) NOPASSWD:/usr/bin/vnstat
www-data ALL=(ALL:ALL) NOPASSWD:/usr/bin/ovpm
www-data ALL=(ALL:ALL) NOPASSWD:/bin/ovpm
www-data ALL=(ALL:ALL) NOPASSWD:/bin/systemctl restart shahanguard
www-data ALL=(ALL:ALL) NOPASSWD:/usr/local/bin/shahanguard
' | sudo EDITOR='tee -a' visudo &
wait

sudo sed -i '/%sudo/s/^/#/' /etc/sudoers &
wait
echo "application/json      json" >> /etc/mime.types
update_install_info "${green}Permission Granted To Apache $plain"
sed -i 's/^memory_limit = .*/memory_limit = 512M/' /etc/php/8.1/apache2/php.ini
grep '^memory_limit' /etc/php/8.1/apache2/php.ini
sudo a2enmod rewrite
sudo service apache2 restart
touch /var/www/html/p/banner.txt
chown -R www-data:www-data /var/www/html/* &
wait
mkdir /var/www/config/
chown www-data:www-data /var/www/config &
wait
systemctl restart mariadb &
wait
systemctl enable mariadb &
wait
sudo phpenmod curl
PHP_INI=$(php -i | grep /.+/php.ini -oE)
sed -i 's/extension=intl/;extension=intl/' ${PHP_INI}
IonCube=$(php -v)
if [[ $IonCube == *"PHP Loader v13"* ]]; then
  echo "IonCube Is Installed :)"
else
sed -i 's@zend_extension = /usr/local/ioncube/ioncube_loader_lin_8.1.so@@' /etc/php/8.1/cli/php.ini
bash <(curl -Ls https://raw.githubusercontent.com/HamedAp/ioncube-loader/main/install.sh --ipv4)
fi
update_install_info "${green}Php Ioncube Installed $plain"

file=/etc/systemd/system/videocall.service
if [ -e "$file" ]; then
    echo "SSH-CALLS exists"
else
apt install git cmake -y
git clone https://github.com/ambrop72/badvpn.git /root/badvpn
mkdir /root/badvpn/badvpn-build
cd  /root/badvpn/badvpn-build
cmake .. -DBUILD_NOTHING_BY_DEFAULT=1 -DBUILD_UDPGW=1 &
wait
make &
wait
cp udpgw/badvpn-udpgw /usr/local/bin
cat >  /etc/systemd/system/videocall.service << ENDOFFILE
[Unit]
Description=UDP forwarding for badvpn-tun2socks
After=nss-lookup.target
[Service]
ExecStart=/usr/local/bin/badvpn-udpgw --loglevel none --listen-addr 127.0.0.1:$udpport --max-clients 999
User=videocall
[Install]
WantedBy=multi-user.target
ENDOFFILE
useradd -m videocall
systemctl enable videocall
systemctl start videocall
update_install_info "${green}SSH Calls Installed $plain"
fi
mysql -e "CREATE DATABASE IF NOT EXISTS ShaHaN;"
db_username=$(panel_config_get username); db_username_status=$?
db_password=$(panel_config_get password); db_password_status=$?
if (( db_username_status == 3 || db_password_status == 3 )); then
    # New installation: config.php still holds the release placeholders.
    db_username=$adminusername
    db_password=$adminpassword
    panel_config_set username "$db_username" && panel_config_set password "$db_password" || {
        echo "Could not write the database account to $panel_config" >&2
        exit 1
    }
elif (( db_username_status != 0 || db_password_status != 0 )); then
    echo "Could not read $panel_config. The database account was not changed." >&2
    exit 1
fi
if ! ensure_panel_db_user "$db_username" "$db_password"; then
    echo "The database does not accept the account in $panel_config. The panel cannot work until this is fixed." >&2
    exit 1
fi
ssh_port=$(head -n 1 <<< "$port" | tr -cd '0-9')
[[ -z "$ssh_port" ]] || panel_config_set port "$ssh_port" ||
    echo "Could not save the SSH port in $panel_config" >&2
admin_exists=$(mysql -N -e "SELECT COUNT(*) FROM ShaHaN.setting WHERE id=1" 2>/dev/null)
sed -i '/panelport/d' /var/www/html/p/config.php
cat >>  /var/www/html/p/config.php << ENDOFFILE
\$panelport = "$panelportt";
ENDOFFILE
mysql -e "use ShaHaN;update users set userport='' where userport like '39%';" &
wait
mysql -e "use ShaHaN;update users set userport='' where userport like '41%';" &
wait
php /var/www/html/p/restoretarikh.php
php /var/www/html/p/system/restoretarikh.php
if (( admin_prompted )); then
    if [[ "${admin_exists:-0}" == 0 ]]; then
        # The schema script creates the first admin from config.php. Save the login
        # that was just typed, which differs after "Reset Admin User & Password".
        mysql <<< "UPDATE ShaHaN.setting SET adminuser=$(sql_quote "$adminusername"), adminpassword=$(sql_quote "$adminpassword") WHERE id=1;"
    else
        # The admin was only unreadable when the installer started. Keep it.
        adminusername=$(mysql -r -N -e "SELECT adminuser FROM ShaHaN.setting WHERE id=1")
        adminpassword=$(mysql -r -N -e "SELECT adminpassword FROM ShaHaN.setting WHERE id=1")
    fi
fi
# Backup, upload and restore in Settings all go through this root helper.
backup_ready=0
backup_helper=/usr/local/sbin/shahan-backup-bundle
if [[ ! -f /var/www/html/p/system/install-backup-bundle.php ]]; then
    echo "The panel ZIP has no p/system/install-backup-bundle.php, so Settings backups cannot work." >&2
elif php /var/www/html/p/system/install-backup-bundle.php /var/www/html &&
     sudo -n -l -U www-data -- "$backup_helper" create >/dev/null 2>&1; then
    backup_ready=1
else
    echo "Settings backup setup failed. The reason is shown above." >&2
fi
php /var/www/html/p/system/install-traffic-accounting.php
rm -fr /var/www/html/update.zip
update_install_info "${green}Database Created $plain"
nowdate=$(date +"%Y-%m-%d-%H-%M-%S")
mysqldump -u root ShaHaN > /var/www/html/p/backup/${nowdate}-update.sql
update_install_info "${green}Create Database Backup $plain"
rnd=$(shuf -i 1-59 -n 1)
crontab -l | grep -v '/p/expire.php'  | crontab  -
crontab -l | grep -v '/p/apptraffic.php'  | crontab  -
crontab -l | grep -v '/p/posttraffic.php'  | crontab  -
crontab -l | grep -v '/p/synctraffic.php'  | crontab  -
crontab -l | grep -v '/p/tgexpire.php'  | crontab  -
crontab -l | grep -v 'p/killusers.sh'  | crontab  -
crontab -l | grep -v '/p/log/log.sh'  | crontab  -
crontab -l | grep -v 'p/versioncheck.php'  | crontab  -
crontab -l | grep -v 'p/plugins/check.php'  | crontab  -
crontab -l | grep -v 'p/autoupdate.php'  | crontab  -
crontab -l | grep -v 'p/checkipauto.php'  | crontab  -
crontab -l | grep -v 'ocserv'  | crontab  -
crontab -l | grep -v 'tuic'  | crontab  -
crontab -l | grep -v 'HamedAp/Ssh-User-management/master/install.sh'  | crontab  -
crontab -l | grep -v '/p/checkipauto.php'  | crontab  -
crontab -l | grep -v '/p/log/clear.sh'  | crontab  -
(crontab -l ; echo "5 * * * * php /var/www/html/p/versioncheck.php >/dev/null 2>&1
* * * * * php /var/www/html/p/expire.php >/dev/null 2>&1
0 4 * * * php /var/www/html/p/apptraffic.php >/dev/null 2>&1
0 0 * * * php /var/www/html/p/tgexpire.php >/dev/null 2>&1
* * * * * php /var/www/html/p/posttraffic.php >/dev/null 2>&1
* * * * * bash /var/www/html/p/killusers.sh >/dev/null 2>&1
* * * * * bash /var/www/html/p/log/log.sh >/dev/null 2>&1
*/5 * * * * bash /var/www/html/p/log/clear.sh >/dev/null 2>&1" ) | crontab - &
wait
sudo timedatectl set-timezone Asia/Tehran
chmod 0646 /var/log/auth.log
update_install_info "${green}Cronjob Set $plain"
if  grep -q "Apache2 Ubuntu Default Page" "/var/www/html/index.html" ; then
cat >  /var/www/html/index.html << ENDOFFILE
<meta http-equiv="refresh" content="0;url=https://zula.ir/" />
ENDOFFILE
fi
rm -fr /var/www/html/h.apk
sudo sed -i 's/AllowOverride None/AllowOverride All/g' /etc/apache2/apache2.conf
systemctl restart apache2
elif command -v yum >/dev/null; then
echo "Only Ubuntu Supported"
fi
cat >  /usr/local/bin/listen << ENDOFFILE
sudo lsof -i -P -n | grep -E '(LISTEN|UDP.*:)'
ENDOFFILE
sudo chmod a+rx /usr/local/bin/listen
touch /var/www/shahanak.txt
touch /var/www/dropport.txt
touch /var/www/cisco.txt
touch /var/www/userlog.txt
sudo chmod 646 /var/www/shahanak.txt
sudo chmod 646 /var/www/dropport.txt
sudo chmod 646 /var/www/cisco.txt
sudo chmod 646 /var/www/userlog.txt
sudo chmod 646 /etc/default/dropbear
touch /etc/ocserv/ocpasswd
echo "
Include "/var/www/banner.conf"
" >> /etc/ssh/sshd_config
sed -i '/Match User/d' /etc/sshd/sshd_config
sed -i '/Banner /d' /etc/sshd/sshd_config
JAILPATH='/jailed'
mkdir -p $JAILPATH
if ! getent group jailed > /dev/null 2>&1
then
  echo "creating jailed group"
  groupadd -r jailed
fi
if ! grep -q "Match group jailed" /etc/ssh/sshd_config
then
  echo "Users Limited From SSH Login"
  echo "
Match group jailed
ForceCommand /bin/false
" >> /etc/ssh/sshd_config
fi
bash <(curl -Ls https://raw.githubusercontent.com/HamedAp/Ssh-User-management/master/php8.1-fix.sh --ipv4)
update_install_info "${green}Security Patched $plain"
sudo sed -i '/AllowTCPForwarding no/d' /etc/ssh/sshd_config &
wait
sudo sed -i 's@ChrootDirectory /jailed@ForceCommand /bin/false@' /etc/ssh/sshd_config &
wait
sudo sed -i '/X11Forwarding no/d' /etc/ssh/sshd_config &
wait
systemctl restart sshd
apt install php8.1-cgi -y
apt install php8.1-sqlite3 -y
rm -fr /var/log/shadowsocks.log
sudo /etc/init.d/shadowsocks restart
sudo tee /etc/sysctl.d/99-ssh-vpn-buffers.conf >/dev/null <<'EOF'
net.core.rmem_default = 262144
net.core.wmem_default = 262144
net.core.rmem_max = 16777216
net.core.wmem_max = 16777216
net.ipv4.tcp_rmem = 4096 87380 16777216
net.ipv4.tcp_wmem = 4096 65536 16777216
EOF
sudo sysctl --system


for sapi in apache2 cgi fpm; do
    sapi_conf="/etc/php/8.1/${sapi}/conf.d"
    if [ -d "$sapi_conf" ]; then
        printf '%s\n' 'session.upload_progress.enabled=0' > "$sapi_conf/99-security-session-upload-progress.ini"
        # p/.htaccess sets these for mod_php only; PHP-FPM and CGI ignore it.
        printf '%s\n' 'upload_max_filesize=512M' 'post_max_size=520M' > "$sapi_conf/99-shahanpanel-upload.ini"
    fi
done
systemctl try-restart php8.1-fpm 2>/dev/null
sudo service apache2 restart

clear
printf "%s" "$(</var/www/html/shahan.txt)"
Green_font_prefix="\033[32m" && Red_font_prefix="\033[31m" && Font_color_suffix="\033[0m"
IonCube=$(php -v)
if [[ $IonCube == *"PHP Loader v13"* ]]; then
  echo -e "${Green_font_prefix}IonCube Is Installed${Font_color_suffix}"
else
echo -e "${Red_font_prefix}IonCube Is NOT Installed${Font_color_suffix}"
fi
string=$(php -v)
if [[ $string == *"8.1"* ]]; then
  echo -e "${Green_font_prefix}PHP8.1 Is Installed${Font_color_suffix}"
else
echo -e "${Red_font_prefix}PHP8.1 Is NOT Installed${Font_color_suffix}"
fi
if [ -e "$file" ]; then
echo -e "${Green_font_prefix}SSH-Calls Is Installed${Font_color_suffix}"
else
echo -e "${Red_font_prefix}SSH-Calls Is NOT Installed${Font_color_suffix}"
fi
printf "\n\n\nPanel Link : http://${ipv4}/${panel_folder}"
printf "\nUserName : \e[31m${adminusername}\e[0m "
printf "\nPassword : \e[31m${adminpassword}\e[0m "
printf "\nPort : \e[31m${port}\e[0m \n"
printf "\nNOW You Can Use ${Green_font_prefix}shahan${Font_color_suffix} and ${Green_font_prefix}shahancheck${Font_color_suffix} and ${Green_font_prefix}listen${Font_color_suffix} Command To See Menu Of Shahan Panel \n"
