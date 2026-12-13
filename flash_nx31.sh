#!/bin/zsh
set -euo pipefail

# --- НАСТРОЙКИ ---
# Версию OpenWrt можно передать аргументом: ./flash_nx31.sh 24.10.6
OPENWRT_VER="${1:-24.10.6}"
FW_DIR="$HOME/Desktop/nx31"
BACKUP_DIR="$HOME/Desktop/nx31_backup"
ROUTER_IP="192.168.1.1"
PC_IP="192.168.1.254"
SSH_SOCK="/tmp/nx31_ssh_mux"

SSH_OPTS=(
  -o HostKeyAlgorithms=+ssh-rsa
  -o StrictHostKeyChecking=no
  -o UserKnownHostsFile=/dev/null
  -o LogLevel=ERROR
  -o ControlPath="$SSH_SOCK"
)

FIP_FILE="openwrt-mediatek-filogic-netis_nx31-bl31-uboot.fip"
BL2_FILE="openwrt-mediatek-filogic-netis_nx31-preloader.bin"
INITRAMFS_FILE="openwrt-mediatek-filogic-netis_nx31-initramfs-recovery.itb"
SYSUPGRADE_FILE="openwrt-mediatek-filogic-netis_nx31-squashfs-sysupgrade.itb"

BASE_URL="https://downloads.openwrt.org/releases/${OPENWRT_VER}/targets/mediatek/filogic/openwrt-${OPENWRT_VER}-mediatek-filogic-netis_nx31"

# --- 1. ПРОВЕРКА И СКАЧИВАНИЕ ФАЙЛОВ ---
mkdir -p "$FW_DIR"

download_if_missing() {
  local target_file="$1"
  local suffix="$2"
  if [[ ! -s "$FW_DIR/$target_file" ]]; then
    echo "⬇️  Скачиваем $target_file (OpenWrt $OPENWRT_VER)..."
    curl -fL --progress-bar "${BASE_URL}-${suffix}" -o "$FW_DIR/$target_file"
  fi
}

download_if_missing "$FIP_FILE" "bl31-uboot.fip"
download_if_missing "$BL2_FILE" "preloader.bin"
download_if_missing "$INITRAMFS_FILE" "initramfs-recovery.itb"
download_if_missing "$SYSUPGRADE_FILE" "squashfs-sysupgrade.itb"

echo "✅ Все 4 файла прошивки готовы в $FW_DIR"
echo ""

# --- 2. ВЫБОР ETHERNET-ИНТЕРФЕЙСА И SUDO ---
echo "⚠️  Перед продолжением отключите Wi-Fi и Брандмауэр на Mac."
echo "Доступные сетевые интерфейсы:"
networksetup -listallnetworkservices | tail -n +2
echo ""
read "ETH_SERVICE?Введите точное название вашего Ethernet-адаптера (например, USB 10/100/1000 LAN): "

if ! networksetup -getinfo "$ETH_SERVICE" &>/dev/null; then
  echo "❌ Интерфейс '$ETH_SERVICE' не найден. Проверьте название и запустите снова."
  exit 1
fi

echo "🔐 Введите пароль от Mac (нужен для TFTP и смены IP):"
sudo -v

# Автоочистка при завершении или ошибке
cleanup() {
  ssh -O exit -o ControlPath="$SSH_SOCK" "admin@$ROUTER_IP" 2>/dev/null || true
  sudo launchctl unload -F /System/Library/LaunchDaemons/tftp.plist 2>/dev/null || true
  sudo rm -f "/private/tftpboot/$INITRAMFS_FILE" 2>/dev/null || true
  sudo networksetup -setdhcp "$ETH_SERVICE" 2>/dev/null || true
}
trap cleanup EXIT

# --- 3. ПОДКЛЮЧЕНИЕ И БЭКАП MTD ---
echo "🔌 Подключаемся к роутеру по SSH (введите пароль от веб-интерфейса роутера)..."
ssh -M -f -N "${SSH_OPTS[@]}" "admin@$ROUTER_IP"

echo "💾 1/6: Делаем бэкап MTD-разделов..."
mkdir -p "$BACKUP_DIR"
ssh "${SSH_OPTS[@]}" "admin@$ROUTER_IP" '
  cat /dev/mtd0 | gzip -1 -c > /tmp/mtd0_spi0.0.bin.gz
  cat /dev/mtd1 | gzip -1 -c > /tmp/mtd1_BL2.bin.gz
  cat /dev/mtd2 | gzip -1 -c > /tmp/mtd2_u-boot-env.bin.gz
  cat /dev/mtd3 | gzip -1 -c > /tmp/mtd3_Factory.bin.gz
  cat /dev/mtd4 | gzip -1 -c > /tmp/mtd4_FIP.bin.gz
  cat /dev/mtd5 | gzip -1 -c > /tmp/mtd5_ubi.bin.gz
'
scp -O "${SSH_OPTS[@]}" "admin@$ROUTER_IP:/tmp/mtd*.bin.gz" "$BACKUP_DIR/"
ssh "${SSH_OPTS[@]}" "admin@$ROUTER_IP" 'rm -f /tmp/mtd*.bin.gz'

if [[ ! -s "$BACKUP_DIR/mtd4_FIP.bin.gz" ]]; then
  echo "❌ Бэкап FIP не скачался или пуст. Остановка ради безопасности."
  exit 1
fi
echo "✅ Бэкап сохранён в $BACKUP_DIR"

# --- 4. ПРОШИВКА ЗАГРУЗЧИКА ---
echo "⬆️  2/6: Загружаем и прошиваем загрузчик (FIP и BL2)..."
scp -O "${SSH_OPTS[@]}" "$FW_DIR/$FIP_FILE" "$FW_DIR/$BL2_FILE" "admin@$ROUTER_IP:/tmp/"

ssh "${SSH_OPTS[@]}" "admin@$ROUTER_IP" "mtd write /tmp/$FIP_FILE FIP"
echo "✅ FIP прошит."

if ssh "${SSH_OPTS[@]}" "admin@$ROUTER_IP" "mtd write /tmp/$BL2_FILE BL2"; then
  echo "✅ BL2 прошит."
else
  echo "⚠️  BL2 заблокирован в стоке (это нормально, можно обновить позже из OpenWrt)."
fi

# --- 5. ЗАПУСК TFTP И СТИРАНИЕ UBI ---
echo "📡 3/6: Поднимаем TFTP-сервер на $PC_IP..."
sudo cp "$FW_DIR/$INITRAMFS_FILE" /private/tftpboot/
sudo chmod 644 "/private/tftpboot/$INITRAMFS_FILE"
sudo launchctl load -F /System/Library/LaunchDaemons/tftp.plist 2>/dev/null || true
sudo launchctl start com.apple.tftpd

echo "🧹 4/6: Стираем раздел ubi и перезагружаем роутер..."
ssh "${SSH_OPTS[@]}" "admin@$ROUTER_IP" "mtd erase ubi && reboot" || true
ssh -O exit -o ControlPath="$SSH_SOCK" "admin@$ROUTER_IP" 2>/dev/null || true

sudo networksetup -setmanual "$ETH_SERVICE" "$PC_IP" 255.255.255.0

# --- 6. ОЖИДАНИЕ INITRAMFS И SYSUPGRADE ---
echo "⏳ 5/6: Ждём загрузку OpenWrt initramfs по TFTP (обычно 1–2 минуты)..."
echo "   (Если через 2 минуты нет ответа — выключите питание роутера, зажмите Reset, включите и держите 10 сек)"
until ping -c 1 -W 1 "$ROUTER_IP" &>/dev/null; do
  sleep 2
done
sleep 5 # Даём Dropbear SSH подняться

echo "🚀 6/6: Загружаем sysupgrade и прошиваем постоянную OpenWrt..."
ssh-keygen -R "$ROUTER_IP" &>/dev/null || true
scp -O -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null "$FW_DIR/$SYSUPGRADE_FILE" "root@$ROUTER_IP:/tmp/"
ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null "root@$ROUTER_IP" "sysupgrade -n /tmp/$SYSUPGRADE_FILE" || true

echo ""
echo "🎉 Готово! Роутер перезагружается в постоянную OpenWrt $OPENWRT_VER."
echo "TFTP остановлен, настройки Ethernet возвращены на DHCP."
echo "Через 1–2 минуты откройте http://192.168.1.1 (логин: root, без пароля)."