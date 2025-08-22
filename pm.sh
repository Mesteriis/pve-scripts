#!/usr/bin/env bash
set -euo pipefail

VMID="${VMID:-9000}"
VMNAME="${VMNAME:-tmpl-debian12-ci}"
DEB_IMG_URL="${DEB_IMG_URL:-https://cloud.debian.org/images/cloud/bookworm/latest/debian-12-genericcloud-amd64.qcow2}"
CORES="${CORES:-2}"
RAM_MB="${RAM_MB:-2048}"
DISK_GB="${DISK_GB:-2}"
DISK_STORAGE="${DISK_STORAGE:-local-lvm}"
CI_STORAGE_DIR="${CI_STORAGE_DIR:-local}"
BRIDGE="${BRIDGE:-vmbr0}"
CI_USER="${CI_USER:-debian}"
CI_PASS="${CI_PASS:-}"

ROOT_PASS="${ROOT_PASS:-H4606b3b2c7d07ef}"
CI_USER_PASS="${CI_USER_PASS:-$ROOT_PASS}"
SSH_PUBKEY_PATH="${SSH_PUBKEY_PATH:-/root/.ssh/id_ed25519.pub}"
ADDITIONAL_PUBKEY="${ADDITIONAL_PUBKEY:-ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIHyXBe0/8Auii32zuI16zbl3mWHtegvwRHpOKo2meaLC avm@mbw.local}"

TZ_VAL="${TZ_VAL:-$(timedatectl show -p Timezone --value 2>/dev/null || cat /etc/timezone)}"
EXTRA_PACKAGES="${EXTRA_PACKAGES:-qemu-guest-agent sudo curl git vim htop bash-completion openssh-server}"

IMG_CACHE_DIR="/var/lib/vz/template/cache/cloud-images"
LOG_DIR="/var/log/proxmox-manager"
LOG_FILE="$LOG_DIR/$(date +%Y%m%d-%H%M%S).log"

mkdir -p "$IMG_CACHE_DIR" "$LOG_DIR" 2>/dev/null || true

readonly RED='\033[0;31m' 
readonly GREEN='\033[0;32m' 
readonly YELLOW='\033[0;33m' 
readonly BLUE='\033[0;34m' 
readonly CYAN='\033[0;36m' 
readonly WHITE='\033[1;37m' 
readonly BOLD='\033[1m' 
readonly RESET='\033[0m'

log() { echo -e "${BLUE}[INFO]${RESET} $*"; echo "[$(date '+%H:%M:%S')] INFO: $*" >> "$LOG_FILE" 2>/dev/null || true; }
warn() { echo -e "${YELLOW}[WARN]${RESET} $*"; echo "[$(date '+%H:%M:%S')] WARN: $*" >> "$LOG_FILE" 2>/dev/null || true; }
err() { echo -e "${RED}[ERROR]${RESET} $*"; echo "[$(date '+%H:%M:%S')] ERROR: $*" >> "$LOG_FILE" 2>/dev/null || true; }
success() { echo -e "${GREEN}[SUCCESS]${RESET} $*"; echo "[$(date '+%H:%M:%S')] SUCCESS: $*" >> "$LOG_FILE" 2>/dev/null || true; }

clear_input_buffer() { while read -r -t 0.1; do :; done 2>/dev/null || true; }

show_menu() {
    local title="$1"
    shift
    local options=("$@")
    clear
    echo -e "${CYAN}${BOLD}╔════════════════════════════════════════════╗${RESET}"
    echo -e "${CYAN}${BOLD}║       Proxmox Template Manager v1.6        ║${RESET}"
    printf "${CYAN}${BOLD}║%40s║${RESET}\n" " $title"
    echo -e "${CYAN}${BOLD}╚════════════════════════════════════════════╝${RESET}"
    echo
    for i in "${!options[@]}"; do
        printf "${WHITE}%2d)${RESET} %s\n" $((i + 1)) "${options[i]}"
    done
    echo
}

get_choice() {
    local max_choice=$1
    local choice
    while true; do
        clear_input_buffer
        printf "${GREEN}${BOLD}Выберите пункт (1-%d) или 'q' для выхода: ${RESET}" "$max_choice"
        if read -r choice 2>/dev/null; then
            if [[ "$choice" == "q" || "$choice" == "Q" || "$choice" == "0" ]]; then
                echo
                success "До свидания!"
                exit 0
            fi
            if [[ "$choice" =~ ^[0-9]+$ ]] && [ "$choice" -ge 1 ] && [ "$choice" -le "$max_choice" ]; then
                echo "$choice"
                return 0
            else
                echo
                warn "Неверный выбор! Введите число от 1 до $max_choice (или 'q' для выхода)"
                sleep 2
            fi
        else
            warn "Ошибка чтения ввода"
            sleep 1
        fi
    done
}

progress_bar() {
    local current=$1 total=$2 prefix="${3:-Прогресс}"
    local width=40
    (( total == 0 )) && return
    local percentage=$((current * 100 / total))
    local filled=$((current * width / total))
    local empty=$((width - filled))
    printf "\r${CYAN}%s${RESET} [" "$prefix"
    printf "${GREEN}%*s" $filled | tr ' ' '█'
    printf "${WHITE}%*s" $empty | tr ' ' '░'
    printf "${RESET}] ${WHITE}${BOLD}%d%%%s" "$percentage" "$RESET"
    (( current == total )) && echo
}

check_environment() {
    log "Проверка окружения..."
    [[ $EUID -ne 0 ]] && { err "Скрипт должен запускаться от root"; exit 1; }
    command -v qm >/dev/null 2>&1 || { err "'qm' не найден. Запускайте на узле Proxmox VE"; exit 1; }
    [[ -r "$SSH_PUBKEY_PATH" ]] || { err "SSH ключ не найден: $SSH_PUBKEY_PATH"; exit 1; }
    success "Окружение проверено"
}

require_pkgs() {
    log "Проверка зависимостей..."
    local pkgs=(curl wget qemu-guest-agent)
    local missing=()
    for pkg in "${pkgs[@]}"; do
        dpkg -s "$pkg" >/dev/null 2>&1 || missing+=("$pkg")
    done
    if [[ ${#missing[@]} -gt 0 ]]; then
        log "Установка недостающих пакетов: ${missing[*]}"
        DEBIAN_FRONTEND=noninteractive apt-get update -qq
        DEBIAN_FRONTEND=noninteractive apt-get install -y -qq "${missing[@]}"
    fi
    success "Зависимости проверены"
}

check_storage() {
    log "Проверка хранилищ..."
    ! pvesm status | awk 'NR>1{print $1}' | grep -qx "$DISK_STORAGE" && {
        err "Хранилище '$DISK_STORAGE' не найдено"
        pvesm status | awk 'NR>1{printf "  - %s (свободно: %s)\n",$1,$4}'
        exit 1
    }
    ! pvesm status | awk 'NR>1{print $1}' | grep -qx "$CI_STORAGE_DIR" && {
        err "CI хранилище '$CI_STORAGE_DIR' не найдено"
        exit 1
    }
    success "Хранилища проверены"
}

ensure_dns() {
    getent hosts cloud.debian.org >/dev/null 2>&1 || {
        warn "Проблемы с DNS. Устанавливаю резервные серверы..."
        printf 'nameserver 1.1.1.1\nnameserver 8.8.8.8\n' > /etc/resolv.conf
    }
}

download_image() {
    local img_name
    img_name="$(basename "$DEB_IMG_URL")"
    local cached_img="$IMG_CACHE_DIR/$img_name"
    [[ -f $cached_img ]] && { log "Образ найден в кэше: $cached_img"; echo "$cached_img"; return; }
    log "Скачивание образа: $img_name"
    ensure_dns
    echo -n "Загрузка: "
    if curl -fL --progress-bar "$DEB_IMG_URL" -o "$cached_img" 2>&1 | while IFS= read -r _; do echo -n "."; done; then
        echo " готово!"
        success "Образ скачан: $cached_img"
    else
        err "Ошибка скачивания образа"
        exit 1
    fi
    echo "$cached_img"
}

create_cloud_init_config() {
    local userdata_name="${VMNAME}-user-data.yaml"
    local userdata_path="/var/lib/vz/snippets/$userdata_name"
    local ssh_keys_file="/var/lib/vz/snippets/${VMNAME}-sshkeys.pub"

    log "Создание файла SSH ключей..."
    { cat "$SSH_PUBKEY_PATH"; echo "$ADDITIONAL_PUBKEY"; } > "$ssh_keys_file"

    log "Создание cloud-init конфигурации..."
    cat > "$userdata_path" <<EOF
#cloud-config
timezone: ${TZ_VAL}
disable_root: false
ssh_pwauth: true
chpasswd:
  list: |
    root:${ROOT_PASS}
    ${CI_USER}:${CI_USER_PASS}
  expire: false
package_update: true
package_upgrade: false
packages:$(printf '\n  - %s' $EXTRA_PACKAGES)
users:
  - name: ${CI_USER}
    lock_passwd: false
    groups: [sudo, adm, netdev]
    shell: /bin/bash
    sudo: ALL=(ALL) NOPASSWD:ALL
    ssh_authorized_keys:
      - $(cat "$SSH_PUBKEY_PATH")
      - ${ADDITIONAL_PUBKEY}
  - name: root
    lock_passwd: false
    ssh_authorized_keys:
      - $(cat "$SSH_PUBKEY_PATH")
      - ${ADDITIONAL_PUBKEY}
write_files:
  - path: /etc/ssh/sshd_config.d/99-custom.conf
    permissions: '0644'
    content: |
      PermitRootLogin yes
      PasswordAuthentication yes
      PubkeyAuthentication yes
  - path: /etc/sysctl.d/99-tuning.conf
    permissions: '0644'
    content: |
      net.ipv4.ip_forward=1
      vm.swappiness=10
runcmd:
  - systemctl enable --now qemu-guest-agent
  - systemctl enable --now ssh
  - systemctl restart ssh
  - mkdir -p /root/.ssh
  - chmod 700 /root/.ssh
  - cp /home/${CI_USER}/.ssh/authorized_keys /root/.ssh/ || true
  - chown root:root /root/.ssh/authorized_keys
  - chmod 600 /root/.ssh/authorized_keys
EOF

    success "Cloud-init конфигурация создана"
    echo "$userdata_name"
}

create_template() {
    log "Начинаем создание шаблона $VMNAME (ID: $VMID)..."
    if qm status "$VMID" &>/dev/null; then
        err "VMID $VMID уже существует!"
        read -p "Нажмите Enter для продолжения..."
        return
    fi

    local total_steps=10
    local step=0
    ((step++)); progress_bar $step $total_steps "Подготовка"; check_storage; pvesm set "$CI_STORAGE_DIR" --content snippets,iso,backup,images,rootdir,vztmpl &>/dev/null || true; mkdir -p /var/lib/vz/snippets; sleep 1
    ((step++)); progress_bar $step $total_steps "Загрузка образа"; img_path=$(download_image); sleep 1
    ((step++)); progress_bar $step $total_steps "Подготовка файлов"; tmp_dir=$(mktemp -d); tmp_img="$tmp_dir/cloud-image.qcow2"; cp "$img_path" "$tmp_img"; trap "rm -rf '$tmp_dir'" EXIT; sleep 1
    ((step++)); progress_bar $step $total_steps "Настройка cloud-init"; userdata_name=$(create_cloud_init_config); sleep 1
    ((step++)); progress_bar $step $total_steps "Создание VM"
    qm create "$VMID" \
      --name "$VMNAME" --memory "$RAM_MB" --cores "$CORES" --cpu host --numa 1 \
      --net0 "virtio,bridge=${BRIDGE}" --scsihw virtio-scsi-single \
      --agent enabled=1,fstrim_cloned_disks=1 --serial0 socket --vga serial0 --tablet 0 --machine q35 &>/dev/null
    sleep 1
    ((step++)); progress_bar $step $total_steps "Импорт диска"
    qm importdisk "$VMID" "$tmp_img" "$DISK_STORAGE" --format qcow2 &>/dev/null
    sleep 1
    ((step++)); progress_bar $step $total_steps "Подключение дисков"
    qm set "$VMID" --scsi0 "$DISK_STORAGE:vm-${VMID}-disk-0",discard=on,ssd=1,iothread=1 &>/dev/null
    qm set "$VMID" --ide2 "$DISK_STORAGE:cloudinit" &>/dev/null
    qm set "$VMID" --boot c --bootdisk scsi0 &>/dev/null
    sleep 1
    ((step++)); progress_bar $step $total_steps "Настройка размера"
    qm resize "$VMID" scsi0 "${DISK_GB}G" &>/dev/null
    sleep 1
    ((step++)); progress_bar $step $total_steps "Финальная настройка"
    ssh_keys_file="/var/lib/vz/snippets/${VMNAME}-sshkeys.pub"
    qm set "$VMID" --ciuser "$CI_USER" --sshkeys "$ssh_keys_file" &>/dev/null
    qm set "$VMID" --cicustom "user=${CI_STORAGE_DIR}:snippets/${userdata_name}" &>/dev/null
    sleep 1
    ((step++)); progress_bar $step $total_steps "Создание шаблона"
    qm template "$VMID" &>/dev/null

    echo
    success "Шаблон $VMNAME (ID: $VMID) успешно создан!"
    echo
    read -p "Нажмите Enter для продолжения..."
}

clone_vm() {
    local template_id=$1 new_id=$2 new_name=$3 new_size_gb=$4 new_ip=$5 new_gw=$6 new_hostname=$7
    log "Клонирование $template_id → $new_id ($new_name)"
    if qm status "$new_id" &>/dev/null; then
        err "VMID $new_id уже существует!"
        read -p "Нажмите Enter для продолжения..."
        return
    fi
    echo -n "Клонирование VM... "
    qm clone "$template_id" "$new_id" --name "$new_name" &>/dev/null
    echo "готово!"
    qm set "$new_id" --net0 "virtio,bridge=$BRIDGE" &>/dev/null
    if [[ $new_ip == dhcp ]]; then
        qm set "$new_id" --ipconfig0 ip=dhcp &>/dev/null
    else
        if [[ -n $new_gw ]]; then
            qm set "$new_id" --ipconfig0 ip="$new_ip",gw="$new_gw" &>/dev/null
        else
            qm set "$new_id" --ipconfig0 ip="$new_ip" &>/dev/null
        fi
    fi
    if [[ -n $new_hostname ]]; then
        local meta="/var/lib/vz/snippets/ci-${new_id}-meta.yaml"
        cat > "$meta" <<EOF
instance-id: $new_id
local-hostname: $new_hostname
EOF
        user_part=$(qm config "$template_id" | grep cicustom | awk '{print $2}' | cut -d, -f1)
        [[ -n $user_part ]] && qm set "$new_id" --cicustom "$user_part,meta=local:snippets/$(basename $meta)" &>/dev/null
    fi
    echo -n "Изменение размера диска... "
    qm resize "$new_id" scsi0 "${new_size_gb}G" &>/dev/null
    echo "готово!"
    success "VM $new_name (ID: $new_id) создана!"
    echo
    read -p "Нажмите Enter для продолжения..."
}

read_input() {
    local prompt=$1 default=$2
    printf "%s [%s]: " "$prompt" "$default"
    read -r val
    echo "${val:-$default}"
}

template_menu() {
    clear; echo -e "${CYAN}${BOLD}=== Создание шаблона ===${RESET}"; echo
    VMID=$(read_input "VMID" "$VMID")
    VMNAME=$(read_input "Имя шаблона" "$VMNAME")
    CORES=$(read_input "Количество ядер" "$CORES")
    RAM_MB=$(read_input "RAM (MB)" "$RAM_MB")
    DISK_GB=$(read_input "Размер диска (GB)" "$DISK_GB")
    echo; echo -e "${WHITE}Доступные хранилища:${RESET}"
    pvesm status | awk 'NR>1{printf "  - %-15s (свободно: %s)\n",$1,$4}'
    DISK_STORAGE=$(read_input "Хранилище для дисков" "$DISK_STORAGE")
    echo; echo -e "${GREEN}${BOLD}Параметры:${RESET}"
    for v in VMID VMNAME CORES RAM_MB DISK_GB DISK_STORAGE; do
        printf "  %s: %s\n" "$v" "${!v}"
    done
    printf "Создать шаблон? (y/N): "; read -r confirm
    if [[ $confirm =~ ^[yY]$ ]]; then
        create_template
    else
        echo
        warn "Создание шаблона отменено"
        read -p "Нажмите Enter для продолжения..."
    fi
}

clone_menu() {
    clear; echo -e "${CYAN}${BOLD}=== Клонирование шаблона ===${RESET}"; echo
    echo -e "${WHITE}Доступные шаблоны:${RESET}"
    if ! qm list | grep template | awk '{printf "  %s - %s\n",$1,$2}'; then
        warn "Шаблоны не найдены!"
        read -p "Нажмите Enter для возврата..."
        return
    fi
    echo
    local template_id new_vmid new_name new_disk_gb new_ip new_gw new_hostname
    template_id=$(read_input "ID шаблона" "")
    new_vmid=$(read_input "Новый VMID" "")
    new_name=$(read_input "Имя VM" "")
    new_disk_gb=$(read_input "Размер диска (GB)" "20")
    read -p "Сеть dhcp/static: " nt
    if [[ $nt == static ]]; then
        new_ip=$(read_input "IP (CIDR)" "")
        new_gw=$(read_input "Шлюз" "")
        new_hostname=$(read_input "Hostname" "$new_name")
    else new_ip=dhcp; new_gw=""; new_hostname="$new_name"; fi
    echo; echo -e "${GREEN}Параметры:${RESET}"
    echo "  Template: $template_id"
    echo "  VMID: $new_vmid"
    echo "  Name: $new_name"
    echo "  Disk: ${new_disk_gb}GB"
    echo "  IP: $new_ip"
    [[ -n $new_gw ]] && echo "  GW: $new_gw"
    echo "  Hostname: $new_hostname"; echo
    read -p "Клонировать? (y/N): " confirm
    if [[ $confirm =~ ^[yY]$ ]]; then
        clone_vm "$template_id" "$new_vmid" "$new_name" "$new_disk_gb" "$new_ip" "$new_gw" "$new_hostname"
    else
        echo
        warn "Клонирование отменено"
        read -p "Нажмите Enter для продолжения..."
    fi
}

list_templates() {
    clear; echo -e "${CYAN}${BOLD}=== Список шаблонов ===${RESET}"; echo
    if qm list | grep -q template; then
        echo -e "${WHITE}${BOLD}VMID  | Имя                    | Статус     | RAM   | Диск${RESET}"
        echo "------|------------------------|------------|-------|------"
        qm list | grep template | while read -r vmid name status ram _ _; do
            disk=$(qm config "$vmid" | grep -E "scsi0|virtio0" | head -1 | grep -o "size=[0-9]*G" | cut -d= -f2 || echo "N/A")
            printf "%-5s | %-22s | %-10s | %-5s | %s\n" "$vmid" "$name" "$status" "$ram" "$disk"
        done
    else warn "Шаблоны не найдены"; fi
    echo; read -p "Нажмите Enter для продолжения..."
}

settings_menu() {
    while true; do
        clear; echo -e "${CYAN}${BOLD}=== Настройки ===${RESET}"; echo
        echo -e "${WHITE}Текущие настройки:${RESET}"
        echo "  SSH ключ: $SSH_PUBKEY_PATH"
        echo "  Кэш образов: $IMG_CACHE_DIR"
        echo "  Логи: $LOG_DIR"
        echo "  Часовой пояс: $TZ_VAL"; echo
        local opts=( "Очистить кэш образов" "Посмотреть последние логи" "Показать использование диска" "Назад" )
        show_menu "Настройки" "${opts[@]}"
        local choice
        choice=$(get_choice ${#opts[@]})
        case $choice in
            1) 
                read -p "Очистить кэш образов? (y/N): " c
                if [[ $c =~ ^[yY]$ ]]; then
                    rm -f "$IMG_CACHE_DIR"/* &>/dev/null && success "Кэш очищен!"
                fi
                read -p "Нажмите Enter для продолжения..."
                ;;
            2) 
                clear; echo -e "${CYAN}${BOLD}=== Последние 30 записей лога ===${RESET}"; echo
                [[ -f $LOG_FILE ]] && tail -n30 "$LOG_FILE" || echo "Лог-файл не найден"
                read -p "Нажмите Enter для продолжения..."
                ;;
            3) 
                clear; echo -e "${CYAN}${BOLD}=== Использование диска ===${RESET}"; echo
                pvesm status | awk 'NR>1{printf "%-15s: %10s / %10s\n",$1,$4,$3}'
                du -sh "$IMG_CACHE_DIR" $LOG_DIR
                read -p "Нажмите Enter для продолжения..."
                ;;
            4) return ;;
        esac
    done
}

declare -a MENU_OPTIONS=("Создать новый шаблон" "Клонировать из шаблона" "Список шаблонов" "Настройки и утилиты" "Выход")

main_menu() {
    while true; do
        show_menu "Главное меню" "${MENU_OPTIONS[@]}"
        local choice
        choice=$(get_choice ${#MENU_OPTIONS[@]})
        case "$choice" in
          1) template_menu ;;
          2) clone_menu ;;
          3) list_templates ;;
          4) settings_menu ;;
          5) echo; success "До свидания!"; exit 0 ;;
        esac
    done
}

main() {
    export LC_ALL=C.UTF-8 LANG=C.UTF-8 LANGUAGE=C.UTF-8
    clear
    echo -e "${CYAN}${BOLD}╔════════════════════════════════════════════╗${RESET}"
    echo -e "${CYAN}${BOLD}║       Proxmox Template Manager v1.6        ║${RESET}"
    echo -e "${CYAN}${BOLD}║         Debian Cloud-Init Templates        ║${RESET}"
    echo -e "${CYAN}${BOLD}╚════════════════════════════════════════════╝${RESET}\n"
    check_environment
    require_pkgs
    case "${1:-}" in
      --create-template) create_template ;;
      --help|-h)
        echo -e "Usage: $0 [--create-template] [--help]"
        ;;
      *) main_menu ;;
    esac
}

trap 'echo -e "\n${YELLOW}Прервано${RESET}"; exit 130' INT TERM
main "$@"

