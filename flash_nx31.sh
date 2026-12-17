#!/bin/zsh
set -euo pipefail

# --- НАСТРОЙКИ ---
# Версию OpenWrt можно передать аргументом: ./flash_nx31.sh 24.10.6
OPENWRT_VER="${1:-24.10.6}"
FW_BASE_DIR="$HOME/Desktop/nx31"
FW_DIR="$FW_BASE_DIR/$OPENWRT_VER"
BACKUP_DIR="$HOME/Desktop/nx31_backup_$(date +%Y%m%d_%H%M%S)"
ROUTER_IP="192.168.1.1"
PC_IP="192.168.1.254"
SSH_SOCK="$(mktemp -u /tmp/nx31_ssh_mux.XXXXXX)"

SSH_BASE_OPTS=(
  -o StrictHostKeyChecking=no
  -o UserKnownHostsFile=/dev/null
  -o LogLevel=ERROR
  -o PubkeyAuthentication=no
  -o IdentitiesOnly=yes
  -o ConnectTimeout=5
  -o ServerAliveInterval=5
  -o ServerAliveCountMax=3
)

STOCK_SSH_OPTS=(
  "${SSH_BASE_OPTS[@]}"
  -o HostKeyAlgorithms=+ssh-rsa
  -o ControlPath="$SSH_SOCK"
)

FIP_FILE="openwrt-mediatek-filogic-netis_nx31-bl31-uboot.fip"
BL2_FILE="openwrt-mediatek-filogic-netis_nx31-preloader.bin"
INITRAMFS_FILE="openwrt-mediatek-filogic-netis_nx31-initramfs-recovery.itb"
SYSUPGRADE_FILE="openwrt-mediatek-filogic-netis_nx31-squashfs-sysupgrade.itb"

RELEASE_DIR_URL="https://downloads.openwrt.org/releases/${OPENWRT_VER}/targets/mediatek/filogic"
BASE_URL="${RELEASE_DIR_URL}/openwrt-${OPENWRT_VER}-mediatek-filogic-netis_nx31"
SHA256_FILE="$FW_DIR/sha256sums"

CLEANED_UP=0
IP_CHANGED=0
TFTP_STARTED=0
SSH_MASTER_STARTED=0
SUDO_KEEPALIVE_PID=""
ETH_SERVICE=""

# Автоочистка при завершении, ошибке, Ctrl+C (INT) или SIGTERM
cleanup() {
  if (( CLEANED_UP )); then
    return 0
  fi
  CLEANED_UP=1

  if (( SSH_MASTER_STARTED )); then
    ssh -O exit -o ControlPath="$SSH_SOCK" "admin@$ROUTER_IP" 2>/dev/null || true
    SSH_MASTER_STARTED=0
  fi
  rm -f "$SSH_SOCK" 2>/dev/null || true

  if (( TFTP_STARTED )); then
    sudo -n launchctl unload -F /System/Library/LaunchDaemons/tftp.plist 2>/dev/null || true
    sudo -n rm -f "/private/tftpboot/$INITRAMFS_FILE" 2>/dev/null || true
    TFTP_STARTED=0
  fi

  if (( IP_CHANGED )) && [[ -n "$ETH_SERVICE" ]]; then
    sudo -n networksetup -setdhcp "$ETH_SERVICE" 2>/dev/null || true
    IP_CHANGED=0
  fi

  if [[ -n "$SUDO_KEEPALIVE_PID" ]]; then
    kill "$SUDO_KEEPALIVE_PID" 2>/dev/null || true
    SUDO_KEEPALIVE_PID=""
  fi
}

trap 'exit 130' INT
trap 'exit 143' TERM
trap cleanup EXIT

# --- 1. ПРОВЕРКА И СКАЧИВАНИЕ ФАЙЛОВ С ПРОВЕРКОЙ SHA-256 ---
mkdir -p "$FW_DIR"

if [[ ! -s "$SHA256_FILE" ]]; then
  echo "⬇️  Скачиваем sha256sums для OpenWrt $OPENWRT_VER..."
  rm -f "${SHA256_FILE}.part"
  curl -fsSL "${RELEASE_DIR_URL}/sha256sums" -o "${SHA256_FILE}.part"
  mv -f "${SHA256_FILE}.part" "$SHA256_FILE"
fi

expected_sha256() {
  local suffix="$1"
  local remote_name="openwrt-${OPENWRT_VER}-mediatek-filogic-netis_nx31-${suffix}"
  awk -v name="$remote_name" '$2 == name || $2 == "*" name { print $1; exit }' "$SHA256_FILE"
}

verify_sha256() {
  local file_path="$1"
  local expected="$2"
  local actual
  actual="$(shasum -a 256 "$file_path" | awk '{print $1}')"
  [[ "$actual" == "$expected" ]]
}

download_and_verify() {
  local target_file="$1"
  local suffix="$2"
  local dst="$FW_DIR/$target_file"
  local tmp="${dst}.part"
  local expected

  expected="$(expected_sha256 "$suffix")"
  if [[ -z "$expected" ]]; then
    echo "❌ Не найден SHA-256 для '$suffix' в $SHA256_FILE (проверьте версию OpenWrt: $OPENWRT_VER)."
    exit 1
  fi

  if [[ -s "$dst" ]] && verify_sha256 "$dst" "$expected"; then
    echo "✅ $target_file (SHA-256 OK)"
    return 0
  fi

  echo "⬇️  Скачиваем $target_file (OpenWrt $OPENWRT_VER)..."
  rm -f "$tmp"
  curl -fL --progress-bar "${BASE_URL}-${suffix}" -o "$tmp"

  if ! verify_sha256 "$tmp" "$expected"; then
    rm -f "$tmp"
    echo "❌ Ошибка SHA-256 для $target_file! Загрузка повреждена."
    exit 1
  fi

  mv -f "$tmp" "$dst"
  echo "✅ $target_file скачан и проверен (SHA-256 OK)"
}

download_and_verify "$FIP_FILE" "bl31-uboot.fip"
download_and_verify "$BL2_FILE" "preloader.bin"
download_and_verify "$INITRAMFS_FILE" "initramfs-recovery.itb"
download_and_verify "$SYSUPGRADE_FILE" "squashfs-sysupgrade.itb"

echo "✅ Все 4 файла прошивки готовы и проверены в $FW_DIR"
echo ""

# --- 2. ВЫБОР ETHERNET-ИНТЕРФЕЙСА, SUDO И НАСТРОЙКА СТАТИЧЕСКОГО IP ---
echo "⚠️  Перед продолжением отключите Wi-Fi и Брандмауэр на Mac."
if /usr/libexec/ApplicationFirewall/socketfilterfw --getglobalstate 2>/dev/null | grep -qi "enabled"; then
  echo "⚠️  Обнаружен включённый Брандмауэр macOS — он может заблокировать TFTP (UDP 69)!"
fi
echo ""
echo "Доступные сетевые интерфейсы:"
networksetup -listallnetworkservices
echo ""
read "ETH_SERVICE?Введите точное название вашего Ethernet-адаптера (например, USB 10/100/1000 LAN): "

if [[ "$ETH_SERVICE" == \** ]] || ! networksetup -getinfo "$ETH_SERVICE" &>/dev/null; then
  echo "❌ Интерфейс '$ETH_SERVICE' не найден или отключён. Проверьте название и запустите снова."
  exit 1
fi

echo "🔐 Введите пароль от Mac (нужен для TFTP и смены IP):"
sudo -v

# Поддерживаем sudo-сессию активной, чтобы она не протухла во время бэкапа/ожидания TFTP
(
  while kill -0 $$ 2>/dev/null; do
    sudo -n true 2>/dev/null || exit 0
    sleep 30
  done
) </dev/null >/dev/null 2>&1 &
SUDO_KEEPALIVE_PID=$!

# Ставим статический IP 192.168.1.254 сразу (та же подсеть 192.168.1.0/24),
# чтобы избежать гонки при перезагрузке роутера в U-Boot TFTP
echo "🌐 Настраиваем статический IP $PC_IP на '$ETH_SERVICE'..."
sudo networksetup -setmanual "$ETH_SERVICE" "$PC_IP" 255.255.255.0
IP_CHANGED=1
sleep 2

# --- 3. ПОДКЛЮЧЕНИЕ И БЭКАП MTD (ПОТОКОВО НА MAC) ---
echo "🔌 Подключаемся к роутеру по SSH (введите пароль от веб-интерфейса роутера)..."
rm -f "$SSH_SOCK"
ssh -M -f -N "${STOCK_SSH_OPTS[@]}" "admin@$ROUTER_IP"
SSH_MASTER_STARTED=1

echo "💾 1/6: Проверяем /proc/mtd и делаем бэкап MTD-разделов в $BACKUP_DIR..."
mkdir -p "$BACKUP_DIR"

ssh "${STOCK_SSH_OPTS[@]}" "admin@$ROUTER_IP" "cat /proc/mtd" > "$BACKUP_DIR/proc_mtd.txt"
for required_part in BL2 u-boot-env Factory FIP ubi; do
  if ! awk -v p="\"$required_part\"" '$4 == p { found=1 } END { exit !found }' "$BACKUP_DIR/proc_mtd.txt"; then
    echo "❌ Раздел '$required_part' не найден в /proc/mtd! Остановка ради безопасности."
    cat "$BACKUP_DIR/proc_mtd.txt"
    exit 1
  fi
done

mtd_dev_by_name() {
  local part_name="$1"
  awk -v p="\"$part_name\"" '$4 == p { sub(/:$/, "", $1); print $1; exit }' "$BACKUP_DIR/proc_mtd.txt"
}

mtd_size_by_dev() {
  local mtd_dev="$1"
  local hex_size
  hex_size="$(awk -v d="${mtd_dev}:" '$1 == d { print $2; exit }' "$BACKUP_DIR/proc_mtd.txt")"
  echo $(( 16#$hex_size ))
}

backup_mtd() {
  local mtd_dev="$1"
  local out_name="$2"
  local out_path="$BACKUP_DIR/$out_name"
  local expected_bytes raw_bytes

  expected_bytes="$(mtd_size_by_dev "$mtd_dev")"
  echo "   • /dev/$mtd_dev → $out_name ($expected_bytes байт)"

  ssh "${STOCK_SSH_OPTS[@]}" "admin@$ROUTER_IP" "cat /dev/$mtd_dev" | gzip -1 -c > "$out_path"

  if ! gzip -t "$out_path" 2>/dev/null; then
    echo "❌ Архив бэкапа повреждён: $out_path. Остановка ради безопасности."
    exit 1
  fi

  raw_bytes="$(gzip -dc "$out_path" | wc -c | tr -d '[:space:]')"
  if (( raw_bytes == 0 || raw_bytes != expected_bytes )); then
    echo "❌ Размер бэкапа $out_name ($raw_bytes байт) не совпадает с /proc/mtd ($expected_bytes байт). Остановка."
    exit 1
  fi
}

if grep -q '^mtd0:' "$BACKUP_DIR/proc_mtd.txt"; then
  backup_mtd "mtd0" "mtd0_spi0.0.bin.gz"
fi
backup_mtd "$(mtd_dev_by_name BL2)" "mtd1_BL2.bin.gz"
backup_mtd "$(mtd_dev_by_name u-boot-env)" "mtd2_u-boot-env.bin.gz"
backup_mtd "$(mtd_dev_by_name Factory)" "mtd3_Factory.bin.gz"
backup_mtd "$(mtd_dev_by_name FIP)" "mtd4_FIP.bin.gz"
backup_mtd "$(mtd_dev_by_name ubi)" "mtd5_ubi.bin.gz"

echo "✅ Все разделы MTD сохранены и проверены в $BACKUP_DIR"

# --- 4. ПРОШИВКА ЗАГРУЗЧИКА ---
echo "⬆️  2/6: Загружаем и проверяем загрузчик (FIP и BL2) на роутере..."
scp -O "${STOCK_SSH_OPTS[@]}" "$FW_DIR/$FIP_FILE" "$FW_DIR/$BL2_FILE" "admin@$ROUTER_IP:/tmp/"

verify_remote_file() {
  local local_file="$1"
  local remote_file="$2"
  local local_size remote_size
  local_size="$(stat -f%z "$local_file")"
  remote_size="$(ssh "${STOCK_SSH_OPTS[@]}" "admin@$ROUTER_IP" "wc -c < '$remote_file'" | tr -d '[:space:]')"
  if [[ "$local_size" != "$remote_size" ]]; then
    echo "❌ Размер $remote_file на роутере ($remote_size) не совпадает с локальным ($local_size)!"
    exit 1
  fi
}

verify_remote_file "$FW_DIR/$FIP_FILE" "/tmp/$FIP_FILE"
verify_remote_file "$FW_DIR/$BL2_FILE" "/tmp/$BL2_FILE"

ssh "${STOCK_SSH_OPTS[@]}" "admin@$ROUTER_IP" "mtd write /tmp/$FIP_FILE FIP"
echo "✅ FIP прошит."

BL2_OUT=""
if BL2_OUT="$(ssh "${STOCK_SSH_OPTS[@]}" "admin@$ROUTER_IP" "mtd write /tmp/$BL2_FILE BL2" 2>&1)"; then
  echo "✅ BL2 прошит."
elif echo "$BL2_OUT" | grep -Eqi "read-only|cannot open|could not open|locked|permission denied"; then
  echo "⚠️  BL2 заблокирован в стоке (это нормально, можно обновить позже из OpenWrt)."
else
  echo "❌ Непредвиденная ошибка при записи BL2:"
  echo "$BL2_OUT"
  echo "⚠️  НЕ перезагружайте роутер, пока не проверите состояние раздела BL2!"
  exit 1
fi

# --- 5. ЗАПУСК TFTP И СТИРАНИЕ UBI ---
echo "📡 3/6: Поднимаем TFTP-сервер на $PC_IP..."
sudo mkdir -p /private/tftpboot
sudo chmod 755 /private/tftpboot
sudo cp "$FW_DIR/$INITRAMFS_FILE" "/private/tftpboot/$INITRAMFS_FILE"
sudo chmod 644 "/private/tftpboot/$INITRAMFS_FILE"
TFTP_STARTED=1

sudo launchctl unload -F /System/Library/LaunchDaemons/tftp.plist 2>/dev/null || true
sudo launchctl load -F /System/Library/LaunchDaemons/tftp.plist
sudo launchctl start com.apple.tftpd
sleep 1

if ! sudo lsof -nP -iUDP:69 2>/dev/null | grep -qE "tftpd|launchd"; then
  echo "❌ TFTP-сервер не слушает UDP-порт 69. Остановка до стирания ubi."
  exit 1
fi
echo "✅ TFTP-сервер активен (UDP 69)."

echo "🧹 4/6: Стираем раздел ubi и перезагружаем роутер..."
ssh "${STOCK_SSH_OPTS[@]}" "admin@$ROUTER_IP" "mtd erase ubi"
ssh "${STOCK_SSH_OPTS[@]}" "admin@$ROUTER_IP" "(sleep 1; reboot) </dev/null >/dev/null 2>&1 &" || true
ssh -O exit -o ControlPath="$SSH_SOCK" "admin@$ROUTER_IP" 2>/dev/null || true
SSH_MASTER_STARTED=0

# --- 6. ОЖИДАНИЕ INITRAMFS И SYSUPGRADE ---
echo "⏳ 5/6: Ждём загрузку OpenWrt initramfs по TFTP (обычно 1–2 минуты)..."
echo "   (Если через 2 минуты нет ответа — выключите питание роутера, зажмите Reset, включите и держите 10 сек)"

# Даём стоку уйти в ребут, чтобы не поймать старый ping/SSH
sleep 10

# На macOS флаг -W у ping задаётся в миллисекундах (1000 мс = 1 сек)
until ping -c 1 -W 1000 "$ROUTER_IP" &>/dev/null; do
  sleep 2
done

echo "🔌 Роутер отвечает на ping, ждём запуска Dropbear SSH..."
until nc -z -w 2 "$ROUTER_IP" 22 &>/dev/null; do
  sleep 2
done

SSH_TRIES=0
until ssh -o BatchMode=yes "${SSH_BASE_OPTS[@]}" "root@$ROUTER_IP" "grep -qi openwrt /etc/os-release" </dev/null &>/dev/null; do
  (( ++SSH_TRIES ))
  if (( SSH_TRIES == 15 )); then
    echo "⚠️  SSH-порт открыт, но OpenWrt initramfs ещё не отвечает без пароля. Продолжаем ждать..."
  fi
  sleep 2
done

echo "🚀 6/6: Загружаем и проверяем sysupgrade..."
ssh-keygen -R "$ROUTER_IP" &>/dev/null || true
scp -O "${SSH_BASE_OPTS[@]}" "$FW_DIR/$SYSUPGRADE_FILE" "root@$ROUTER_IP:/tmp/"

ssh "${SSH_BASE_OPTS[@]}" "root@$ROUTER_IP" "sysupgrade -T /tmp/$SYSUPGRADE_FILE"

echo "🔥 Прошиваем постоянную OpenWrt (sysupgrade -n)..."
SYSUPGRADE_RC=0
ssh "${SSH_BASE_OPTS[@]}" "root@$ROUTER_IP" "sysupgrade -n /tmp/$SYSUPGRADE_FILE" || SYSUPGRADE_RC=$?
if (( SYSUPGRADE_RC != 0 && SYSUPGRADE_RC != 255 )); then
  echo "❌ sysupgrade завершился с ошибкой (код $SYSUPGRADE_RC)!"
  exit 1
fi

cleanup

echo ""
echo "🎉 Готово! Роутер перезагружается в постоянную OpenWrt $OPENWRT_VER."
echo "TFTP остановлен, настройки Ethernet возвращены на DHCP."
echo "Через 1–2 минуты откройте http://192.168.1.1 (логин: root, без пароля)."
