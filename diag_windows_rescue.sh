#!/bin/bash
# diag_windows_rescue.sh — read-only diagnosis of a WINDOWS server booted into a LINUX rescue system
# (Hetzner Rescue, OVH rescue, any live Linux). Changes nothing: Windows partitions are mounted READ-ONLY.
# Run as root:   bash diag_windows_rescue.sh
# Checks: disk health (SMART), partitions, NTFS "dirty" flag, free space, crash dumps (blue screens),
# pending Windows updates, and Windows event logs (unexpected shutdowns, blue screens, disk/NTFS/hardware errors,
# low memory, crashed services) for the last 30 days, local accounts (when the password was changed, by whom and from which IP,
# new accounts, remote logins, password brute force). Report: diag_windows_<host>_<date>.txt next to the script.
LC_ALL=C
DIR="$(dirname "$(readlink -f "$0")")"; DAYS=${DAYS:-30}
OUT="$DIR/diag_windows_$(hostname -s)_$(date +%Y%m%d_%H%M).txt"
ISSUES=(); bad(){ ISSUES+=("🔴 $*"); }; warn(){ ISSUES+=("🟡 $*"); }; note(){ ISSUES+=("ℹ️ $*"); }
SEC=$(mktemp); MNT=$(mktemp -d /tmp/winro.XXXX); trap 'for m in "$MNT"/*; do mountpoint -q "$m" && umount "$m"; done; rm -rf "$SEC" "$MNT"' EXIT
sec(){ printf '\n==================== %s\n' "$*" >> "$SEC"; }
run(){ { echo "\$ $*"; timeout 120 bash -c "$*" 2>&1 | head -n 200; } >> "$SEC"; }
has(){ command -v "$1" >/dev/null 2>&1; }
[ "$(id -u)" = 0 ] || { echo "Нужен root: sudo bash $0"; exit 1; }
# Машиночитаемая сводка для расширения/ИИ: одна строка на диск, значения SMART без разбора текста. «-» — показателя нет.
pvsummary(){ local os="$1" d i a v
  echo "===PVSUMMARY==="
  echo "os=$os cpu=\"$(grep -m1 'model name' /proc/cpuinfo | cut -d: -f2 | xargs)\" threads=$(nproc) ram_gb=$(free -g | awk '/Mem:/{print $2}')"
  echo "nvme_pci=$( (lspci -d ::0108 2>/dev/null || lspci 2>/dev/null | grep -i 'non-volatile') | grep -c . ) nvme_disks=$(lsblk -dno NAME,TYPE | awk '$2=="disk" && $1 ~ /^nvme/' | grep -c .) disks=$(lsblk -dno NAME,TYPE | awk '$2=="disk"' | grep -vE '^(loop|zram|sr|ram|nbd|rbd)' | grep -c .)"
  for d in $(lsblk -dno NAME,TYPE | awk '$2=="disk"{print $1}' | grep -vE '^(loop|zram|sr|ram|nbd|rbd)'); do
    i=$(smartctl -i /dev/$d 2>/dev/null); a=$(smartctl -H -A /dev/$d 2>/dev/null)
    f(){ printf "%s\n%s\n" "$i" "$a" | awk -F: -v k="$1" '$1 ~ "^"k"$" {sub(/^[ \t]+/,"",$2); for(j=3;j<=NF;j++) $2=$2":"$j; print $2; exit}'; }
    at(){ echo "$a" | awk -v n="$1" '$2==n{print $10; exit}' | grep -oE '^[0-9]+'; }
    nv(){ f "$1" | tr -d ' ,%' | grep -oE '^(0x)?[0-9a-fA-F]+'; }
    local model serial typ health poh temp
    model=$(f '(Device Model|Model Number|Product)' | tr -d '"'); serial=$(f 'Serial Number' | tr -d ' ')
    case "$d" in nvme*) typ=nvme;; *) [ "$(cat /sys/block/$d/queue/rotational 2>/dev/null)" = 1 ] && typ=hdd || typ=ssd;; esac
    health=$(f '(SMART overall-health self-assessment test result|SMART Health Status)' | awk '{print $1}')
    poh=$(at Power_On_Hours); [ -z "$poh" ] && poh=$(nv 'Power On Hours')
    temp=$(at Temperature_Celsius); [ -z "$temp" ] && temp=$(f 'Temperature' | grep -oE '^[0-9]+')
    printf 'DISK dev=/dev/%s type=%s size=%s model="%s" serial=%s health=%s realloc=%s pending=%s uncorr=%s crc=%s media=%s wear=%s crit=%s temp=%s poh=%s unsafe=%s errlog=%s cycles=%s\n' \
      "$d" "$typ" "$(lsblk -dno SIZE /dev/$d | xargs)" "${model:--}" "${serial:--}" "${health:-unknown}" \
      "$(v=$(at Reallocated_Sector_Ct); echo ${v:--})" "$(v=$(at Current_Pending_Sector); echo ${v:--})" "$(v=$(at Offline_Uncorrectable); echo ${v:--})" "$(v=$(at UDMA_CRC_Error_Count); echo ${v:--})" \
      "$(v=$(nv 'Media and Data Integrity Errors'); echo ${v:--})" "$(v=$(nv 'Percentage Used'); [ -z "$v" ] && v=$(echo "$a" | awk '$2 ~ /^(Wear_Leveling_Count|Media_Wearout_Indicator|Percent_Lifetime_Remain)$/{print 100-$4; exit}'); echo ${v:--})" \
      "$(v=$(nv 'Critical Warning'); echo ${v:--})" "${temp:--}" "${poh:--}" "$(v=$(nv 'Unsafe Shutdowns'); echo ${v:--})" \
      "$(v=$(nv 'Error Information Log Entries'); [ -z "$v" ] && v=$(smartctl -l error /dev/$d 2>/dev/null | awk '/ATA Error Count:/{print $4; exit}'); echo ${v:--})" \
      "$(v=$(nv 'Power Cycles'); [ -z "$v" ] && v=$(at Power_Cycle_Count); echo ${v:--})"
  done
  echo "===PVSUMMARY-END==="; }
inst(){ # install a missing tool in the rescue system (only the rescue RAM disk is touched, not Windows)
  has apt-get && { apt-get -qq update >/dev/null 2>&1; DEBIAN_FRONTEND=noninteractive apt-get -qq install -y "$@" >/dev/null 2>&1; return; }
  has dnf && { dnf -q install -y "$@" >/dev/null 2>&1; return; }; has yum && yum -q install -y "$@" >/dev/null 2>&1; }
has smartctl || inst smartmontools
has ntfsinfo || inst ntfs-3g
echo "Шаг 1/4: диски и SMART..."

sec "Disks"
run "lsblk -o NAME,SIZE,TYPE,FSTYPE,LABEL,MODEL,SERIAL"
if has smartctl; then
  for d in $(lsblk -dno NAME,TYPE | awk '$2=="disk"{print $1}' | grep -vE '^(loop|zram|sr|ram|nbd|rbd)'); do
    run "smartctl -H -A /dev/$d"
    smartctl -H /dev/$d 2>/dev/null | grep -qiE 'FAILED|FAILING' && bad "диск /dev/$d: SMART сообщает о неисправности"
    a=$(smartctl -A /dev/$d 2>/dev/null)
    for attr in Reallocated_Sector_Ct Current_Pending_Sector Offline_Uncorrectable; do
      v=$(echo "$a" | awk -v n="$attr" '$2==n{print $10}'); [ -n "$v" ] && [ "$v" -gt 0 ] 2>/dev/null && bad "диск /dev/$d: $attr = $v (битые сектора)"; done
    me=$(echo "$a" | awk -F: '/Media and Data Integrity Errors/{gsub(/ /,"",$2);print $2}'); [ -n "$me" ] && [ "$me" != 0 ] && bad "NVMe /dev/$d: ошибки целостности данных = $me"
    pu=$(echo "$a" | awk -F: '/Percentage Used/{gsub(/[ %]/,"",$2);print $2}'); [ -n "$pu" ] && [ "$pu" -ge 80 ] 2>/dev/null && warn "NVMe /dev/$d: износ ${pu}%"
  done
else warn "smartctl недоступен — здоровье дисков не проверено"; fi

# Пропавшие диски: NVMe-контроллер есть на шине PCI, но диска нет (отвалился/отключён ядром после таймаута)
sec "Disk controllers (PCI) and NVMe state"
run "lspci -nn 2>/dev/null | grep -iE 'non-volatile|nvme|sata|raid|sas|scsi'"
for c in /sys/class/nvme/nvme*; do [ -e "$c" ] || continue; n=$(basename "$c")
  mdl=$(cat "$c/model" 2>/dev/null | xargs); sn=$(cat "$c/serial" 2>/dev/null | xargs); st=$(cat "$c/state" 2>/dev/null); addr=$(cat "$c/address" 2>/dev/null)
  echo "$n: state=${st:-?} model=$mdl serial=$sn pci=$addr namespaces=$(ls -d "$c"/${n}n* 2>/dev/null | xargs -n1 basename 2>/dev/null | xargs)" >> "$SEC"
  if [ "$st" != "live" ] || ! ls -d "$c"/${n}n* >/dev/null 2>&1; then bad "NVMe $n${mdl:+ ($mdl${sn:+, SN $sn})}${addr:+, PCI $addr}: не работает (состояние ${st:-неизвестно}) — диск не виден системе"; fi
done
np=$( (lspci -d ::0108 2>/dev/null || lspci 2>/dev/null | grep -i 'non-volatile') | grep -c . ); nc=$(ls -d /sys/class/nvme/nvme* 2>/dev/null | grep -c .); nd=$(lsblk -dno NAME,TYPE | awk '$2=="disk" && $1 ~ /^nvme/' | grep -c .)
echo "NVMe: контроллеров на PCI $np, видит ядро $nc, дисков $nd" >> "$SEC"
[ "$np" -gt "$nd" ] && bad "на шине PCI NVMe-контроллеров: $np, а дисков NVMe в системе: $nd — один диск пропал (не отвечает или отключён ядром)"
DN=$(dmesg 2>/dev/null | grep -aiE 'nvme[0-9]+: .*(disable controller|controller is down|Removing after probe failure|Device not ready|failed to set APST|Identify .* failed|frozen state)|ata[0-9.]+: (failed to IDENTIFY|link is slow|COMRESET failed)' | tail -n 10)
[ -n "$DN" ] && { echo "$DN" >> "$SEC"; for k in $(echo "$DN" | grep -oE 'nvme[0-9]+' | sort -u); do bad "контроллер $k отключён ядром после ошибки: $(echo "$DN" | grep "$k" | tail -1 | sed -E 's/^\[[^]]*\] *//' | cut -c1-120)"; done; }
run "dmesg 2>/dev/null | grep -aiE 'nvme|ata[0-9]+[.:]' | head -n 40"
# диски без разделов
for d in $(lsblk -dno NAME,TYPE | awk '$2=="disk"{print $1}' | grep -vE '^(loop|zram|sr|ram|nbd|rbd)'); do
  [ "$(lsblk -no NAME "/dev/$d" | wc -l)" -le 1 ] && [ -z "$(lsblk -dno FSTYPE "/dev/$d")" ] && note "диск /dev/$d без разделов (пустой, или система была на другом диске, или таблица разделов повреждена)"
done
[ -r /proc/mdstat ] && grep -q '^md' /proc/mdstat && { run "cat /proc/mdstat"; grep -qE '\[[U_]*_[U_]*\]' /proc/mdstat && bad "программный RAID деградировал"; }
has mdadm && run "mdadm --examine --scan 2>/dev/null"
grep -qiE 'ddf|isw|imsm' <(lsblk -o FSTYPE 2>/dev/null) && warn "есть диски в аппаратном/Intel RAID — Windows-тома могут быть видны только через dmraid/mdadm"

echo "Шаг 2/4: разделы Windows (только чтение)..."
sec "Memory modules"
# модули памяти: сколько, тип, частота, ECC. Четыре небуферизованных DDR5 на высокой частоте — частая причина «случайных» сбоев
if has python3 && [ -f "$DIR/hw_memory.py" ]; then
  mm=$(python3 "$DIR/hw_memory.py" modules 2>&1); echo "$mm" >> "$SEC"
  while IFS= read -r l; do ISSUES+=("${l#!! }"); done < <(echo "$mm" | grep '^!! ')
else dmidecode -t 17 2>/dev/null | grep -E 'Size:|Type:|Speed:|Part Number:|Locator:' | grep -v 'No Module' >> "$SEC"; fi

sec "NTFS partitions"
WINROOT=""; n=0; BOOTL=()
for p in $(lsblk -lno NAME,FSTYPE | awk '$2=="ntfs"{print $1}'); do
  dev=/dev/$p; n=$((n+1))
  run "ntfsinfo -m $dev 2>/dev/null | grep -iE 'Volume Name|Volume Flags|Cluster Size|Volume Size'"
  NI=$(timeout 60 ntfsinfo -m "$dev" 2>&1)
  echo "$NI" | grep -i 'Volume Flags' | grep -qi dirty && bad "раздел $dev помечен как «с ошибками» (dirty) — Windows хочет chkdsk"
  # ntfsinfo отказался открыть том — по его сообщению понятно почему
  if ! echo "$NI" | grep -qi 'Volume Name'; then
    echo "ntfsinfo $dev отказался открыть том: $(echo "$NI" | grep -v '^$' | head -n 2 | tr '\n' ' ' | cut -c1-200)" >> "$SEC"
    run "ntfsinfo -f -m $dev 2>/dev/null | grep -iE 'Volume Name|Volume Flags|Cluster Size|Volume Size'"
    if echo "$NI" | grep -qiE 'scheduled for check|volume is dirty'; then bad "раздел $dev помечен для проверки диска (dirty): при загрузке Windows сначала запустит chkdsk («Scanning and repairing drive») — на большом томе это может идти часами; если загрузка зависает или повторяется по кругу — запустить chkdsk C: /f вручную из среды восстановления Windows"
    elif echo "$NI" | grep -qiE 'hibernat|fast restart|fast startup|unsafe state'; then warn "раздел $dev: Windows в гибернации/быстром запуске — том не закрыт"
    elif echo "$NI" | grep -qiE 'journal file is unclean|safely powered off'; then warn "раздел $dev не закрыт штатно (журнал NTFS не сброшен — после жёсткого сброса/зависания): при загрузке Windows может запустить проверку диска (chkdsk)"
    elif echo "$NI" | grep -qiE 'exclusively opened|already mounted|in use'; then note "раздел $dev уже открыт другим процессом — ntfsinfo пропущен"
    else warn "раздел $dev: ntfsinfo не смог прочитать том — возможное повреждение NTFS ($(echo "$NI" | grep -v '^$' | head -n 1 | cut -c1-120))"; fi
  fi
  m="$MNT/$p"; mkdir -p "$m"
  if mount -t ntfs-3g -o ro "$dev" "$m" 2>>"$SEC" || mount -o ro "$dev" "$m" 2>>"$SEC"; then
    run "df -h $m"
    pct=$(df -P "$m" | awk 'NR==2{print int($5)}'); [ "${pct:-0}" -ge 95 ] && bad "раздел $dev заполнен на ${pct}%" || { [ "${pct:-0}" -ge 88 ] && warn "раздел $dev заполнен на ${pct}%"; }
    [ -f "$m/hiberfil.sys" ] && run "ls -la $m/hiberfil.sys"
    for w in "$m/Windows" "$m/WINDOWS"; do [ -d "$w/System32" ] && WINROOT="$w"; done
    # загрузчик: BIOS/Legacy — bootmgr + Boot/BCD на активном разделе (обычно «System Reserved»)
    for b in "$m/Boot/BCD" "$m/boot/BCD" "$m/BOOT/BCD"; do [ -f "$b" ] && { [ -f "$m/bootmgr" ] || [ -f "$m/BOOTMGR" ]; } && BOOTL+=("$dev bios $(date -u -r "$b" '+%F %H:%M')"); done
  else warn "раздел $dev не удалось подключить даже на чтение (повреждение или Windows в гибернации/быстром запуске)"; fi
done
# загрузчик UEFI — EFI-раздел (FAT32) с EFI/Microsoft/Boot/BCD
for p in $(lsblk -lno NAME,FSTYPE | awk '$2=="vfat"{print $1}'); do
  m="$MNT/$p"; mkdir -p "$m"
  if mount -o ro "/dev/$p" "$m" 2>/dev/null; then
    b=$(ls -d "$m"/[Ee][Ff][Ii]/[Mm]icrosoft/[Bb]oot/BCD 2>/dev/null | head -1)
    [ -n "$b" ] && BOOTL+=("/dev/$p uefi $(date -u -r "$b" '+%F %H:%M')")
  fi
done
sec "Boot loader"
if [ $n -gt 0 ]; then
  if [ ${#BOOTL[@]} -eq 0 ]; then bad "загрузчик Windows (bootmgr + BCD или EFI\\Microsoft\\Boot) не найден ни на одном разделе — сервер не может начать загрузку Windows; нужно восстановить загрузчик (bcdboot) с установочного образа"
  else
    for x in "${BOOTL[@]}"; do set -- $x; part=$1; mode=$2; disk=/dev/$(lsblk -no PKNAME "$part" | head -1); pt=$(lsblk -dno PTTYPE "$disk" 2>/dev/null)
      echo "загрузчик: $part, режим $([ "$mode" = uefi ] && echo UEFI || echo 'BIOS/Legacy'), диск $disk ($pt), BCD изменён $3 $4 UTC" >> "$SEC"
      if [ "$mode" = bios ] && [ "$pt" = dos ] && has sfdisk && ! sfdisk -d "$disk" 2>/dev/null | grep -F "$part" | grep -q bootable; then
        bad "раздел с загрузчиком $part не помечен активным (bootable) — BIOS не начнёт загрузку с этого диска"
      fi
      [ "$mode" = bios ] && [ "$pt" = gpt ] && warn "загрузчик BIOS/Legacy на диске с разметкой GPT ($disk) — загрузка возможна только в режиме UEFI; проверьте режим загрузки"
    done
    nd=$(lsblk -dno NAME,TYPE | awk '$2=="disk"' | grep -vcE '^(loop|zram|sr|ram|nbd|rbd)')
    set -- ${BOOTL[0]}; bd=/dev/$(lsblk -no PKNAME "$1" | head -1)
    [ "$nd" -gt 1 ] && note "Windows загружается с диска $bd ($(lsblk -dno MODEL,SERIAL "$bd" | xargs)), режим $([ "$2" = uefi ] && echo UEFI || echo 'BIOS/Legacy') — если Windows «не загружается», проверьте в BIOS/KVM, что первым в порядке загрузки стоит именно этот диск, а не второй"
  fi
  run "for d in \$(lsblk -dno NAME,TYPE | awk '\$2==\"disk\"{print \$1}' | grep -vE '^(loop|zram|sr|ram|nbd|rbd)'); do echo \"/dev/\$d: \$(lsblk -dno PTTYPE /dev/\$d)\"; sfdisk -d /dev/\$d 2>/dev/null | grep -E 'bootable|type=' | head -6; done"
fi
[ $n = 0 ] && bad "разделов NTFS не найдено — диск Windows не виден (умер диск, RAID-контроллер или BitLocker)"
lsblk -lno FSTYPE | grep -qi bitlocker && warn "есть тома BitLocker — без ключа восстановления их содержимое не прочитать"
[ -n "$n" ] && [ $n -gt 0 ] && [ -z "$WINROOT" ] && bad "папка Windows не найдена ни на одном разделе"

if [ -n "$WINROOT" ]; then
  echo "Шаг 3/4: дампы падений и обновления..."
  sec "Windows folder: $WINROOT"
  run "ls -la '$WINROOT/Minidump' 2>/dev/null | tail -20; ls -la '$WINROOT/MEMORY.DMP' 2>/dev/null"
  nd=$(command find "$WINROOT/Minidump" -maxdepth 1 -iname '*.dmp' -mtime -$DAYS 2>/dev/null | wc -l)
  [ "$nd" -gt 0 ] && bad "синих экранов за $DAYS дн. (минидампы): $nd — последний $(ls -t "$WINROOT"/Minidump/*.dmp 2>/dev/null | head -1 | xargs -r stat -c %y | cut -c1-16)"
  [ -f "$WINROOT/MEMORY.DMP" ] && warn "есть полный дамп памяти MEMORY.DMP от $(stat -c %y "$WINROOT/MEMORY.DMP" | cut -c1-16)"
  # коды синих экранов прямо из файлов дампов (то, что обычно показывает WinDbg): разные коды «повреждения памяти» → подозрение на RAM
  if [ -f "$DIR/hw_memory.py" ] && has python3; then
    dm=$(python3 "$DIR/hw_memory.py" dumps "$WINROOT" "$DAYS" 2>&1); echo "$dm" >> "$SEC"
    while IFS= read -r l; do ISSUES+=("${l#!! }"); done < <(echo "$dm" | grep '^!! ')
  fi
  [ -f "$WINROOT/WinSxS/pending.xml" ] && warn "есть незавершённая установка обновлений (WinSxS/pending.xml) — частая причина долгой/зависшей загрузки"
  run "ls -la '$WINROOT/WinSxS/pending.xml' '$WINROOT/SoftwareDistribution/Download' 2>/dev/null | head"
  run "ls -lt '$WINROOT/Logs/CBS' 2>/dev/null | head -5"
  run "tail -c 3000 '$WINROOT/Logs/CBS/CBS.log' 2>/dev/null | grep -iE 'error|fail' | tail -10"
  run "ls -la '$WINROOT/System32/LogFiles/Srt/SrtTrail.txt' 2>/dev/null && tail -40 '$WINROOT/System32/LogFiles/Srt/SrtTrail.txt'"
  [ -f "$WINROOT/System32/LogFiles/Srt/SrtTrail.txt" ] && grep -qiE 'root cause found' "$WINROOT/System32/LogFiles/Srt/SrtTrail.txt" && warn "автовосстановление Windows записало причину сбоя загрузки (SrtTrail.txt — см. подробности)"

  echo "Шаг 4/4: журналы событий Windows за $DAYS дн. (несколько минут)..."
  sec "Windows event logs (last $DAYS days)"
  PY=python3; VENV=/tmp/evtx_venv
  if ! $PY -c 'import Evtx' 2>/dev/null; then
    has python3 || inst python3
    { $PY -m venv $VENV || { inst python3-venv && $PY -m venv $VENV; }; } >/dev/null 2>&1 && { $VENV/bin/pip -q install python-evtx >/dev/null 2>&1 || { $VENV/bin/pip -q install setuptools wheel && $VENV/bin/pip -q install --no-build-isolation python-evtx; } >/dev/null 2>&1; } && PY=$VENV/bin/python
  fi
  REP="$DIR/win_evtx_report.py"
  [ -f "$REP" ] || curl -fsSL "${DIAG_BASE:-https://raw.githubusercontent.com/vadimpokrov396-ship-it/server-diag/main}/win_evtx_report.py" -o /tmp/win_evtx_report.py 2>/dev/null && [ -f /tmp/win_evtx_report.py ] && REP=/tmp/win_evtx_report.py
  if $PY -c 'import Evtx' 2>/dev/null && [ -f "$REP" ]; then
    ev=$($PY "$REP" "$WINROOT" "$DAYS" 2>&1); echo "$ev" >> "$SEC"
    while IFS= read -r l; do ISSUES+=("${l#!! }"); done < <(echo "$ev" | grep '^!! ')
  else warn "не удалось поставить разборщик журналов (нет интернета в rescue?) — журналы событий не проверены"; fi
  # учётные записи: когда менялся пароль (SAM), кто его менял и откуда входили (журнал Security)
  ACC="$DIR/win_accounts.py"
  [ -f "$ACC" ] || { curl -fsSL "${DIAG_BASE:-https://raw.githubusercontent.com/vadimpokrov396-ship-it/server-diag/main}/win_accounts.py" -o /tmp/win_accounts.py 2>/dev/null && ACC=/tmp/win_accounts.py; }
  if [ -f "$ACC" ] && has python3; then
    echo "  + учётные записи, смена пароля и входы (SAM, журнал Security)..."
    sec "Accounts, password changes and logins"
    ac=$(timeout 300 $PY "$ACC" "$WINROOT" "$DAYS" 2>&1); echo "$ac" >> "$SEC"
    while IFS= read -r l; do ISSUES+=("${l#!! }"); done < <(echo "$ac" | grep '^!! ')
  fi
  # частые причины «пропал доступ / не загружается» на стороне Windows: RDP, брандмауэр, IP, безопасный режим, обновления, chkdsk
  # и что ставили перед сбоем (VPN, антивирус, сетевой фильтр) — по реестру, без сторонних модулей
  CHG="$DIR/win_changes.py"
  [ -f "$CHG" ] || { curl -fsSL "${DIAG_BASE:-https://raw.githubusercontent.com/vadimpokrov396-ship-it/server-diag/main}/win_changes.py" -o /tmp/win_changes.py 2>/dev/null && CHG=/tmp/win_changes.py; [ -f /tmp/win_accounts.py ] || cp "$ACC" /tmp/win_accounts.py 2>/dev/null; }
  if [ -f "$CHG" ] && has python3; then
    echo "  + настройки доступа и что меняли перед сбоем (реестр)..."
    sec "Access settings and recent changes (RDP, firewall, network, updates, installed software)"
    MYIPS=$(ip -4 -o addr show scope global 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | paste -sd, -)
    ch=$(timeout 240 $PY "$CHG" "$WINROOT" "$DAYS" "$MYIPS" 2>&1); echo "$ch" >> "$SEC"
    while IFS= read -r l; do ISSUES+=("${l#!! }"); done < <(echo "$ch" | grep '^!! ')
  fi
  # системный диск заполнен — Windows не может войти в профиль, обновиться и писать журналы
  WM=$(findmnt -no TARGET -T "$WINROOT" 2>/dev/null)
  if [ -n "$WM" ]; then
    FREE=$(df -Pm "$WM" 2>/dev/null | awk 'NR==2{print $4}'); TOT=$(df -Pm "$WM" 2>/dev/null | awk 'NR==2{print $2}')
    if [ -n "$FREE" ] && [ -n "$TOT" ] && [ "$TOT" -gt 0 ]; then
      echo "системный диск Windows: свободно ${FREE} МБ из ${TOT} МБ" >> "$SEC"
      if [ "$FREE" -lt 500 ]; then bad "системный диск Windows ЗАПОЛНЕН: свободно ${FREE} МБ из $((TOT/1024)) ГБ — Windows не может загрузить профиль пользователя, установить обновления и работать нормально; частая причина «чёрный экран после входа» и «не пускает по RDP»"
      elif [ "$FREE" -lt 3000 ] || [ $((FREE*100/TOT)) -lt 3 ]; then warn "на системном диске Windows почти нет места: свободно ${FREE} МБ из $((TOT/1024)) ГБ — обновления и вход по RDP могут не работать"; fi
    fi
  fi
fi

# Полные SMART-логи каждого диска (smartctl -x) — для поля «Entire SMART log» в заявке дата-центру
sec "SMART full logs (smartctl -x)"
if has smartctl; then for d in $(lsblk -dno NAME,TYPE | awk '$2=="disk"{print $1}' | grep -vE '^(loop|zram|sr|ram|nbd|rbd)'); do
  { echo "===SMART-FULL /dev/$d==="; timeout 90 smartctl -x /dev/$d 2>&1 | head -n 400; echo "===SMART-END==="; } >> "$SEC"; done; fi

{ echo "ДИАГНОСТИКА WINDOWS (из rescue) $(hostname) — $(date '+%F %T %Z')"
  echo
  if [ ${#ISSUES[@]} -eq 0 ]; then echo "✅ Проблем не найдено."; else echo "Найдено: ${#ISSUES[@]}"; printf '%s\n' "${ISSUES[@]}"; fi
  echo; pvsummary windows
  echo; echo "Подробности ниже."; cat "$SEC"; } > "$OUT"
sed -n '1,/Подробности ниже/p' "$OUT"
echo "Полный отчёт: $OUT"
